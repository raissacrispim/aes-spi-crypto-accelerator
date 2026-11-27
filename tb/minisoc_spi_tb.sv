`timescale 1ns/1ps

// Testbench dirigido do front-end SPI, do banco de registradores e do PLL mock.
//
// Um mestre SPI (Mode 0, MSB-first, quadros de 40 bits, spi_sclk de 25 MHz)
// acessa o minisoc_spi; o minisoc_pll_mock recebe PLL_ENABLE e PLL_DIV_SEL do
// banco e devolve PLL_LOCKED.
//
// Verificacoes:
//   1. Valores de reset de todos os registradores e VERSION.
//   2. Escrita e leitura via SPI de todos os registradores R/W, com dois
//      padroes, e conferencia das saidas de configuracao.
//   3. Bits reservados de AES_CONTROL e SYSTEM_CONTROL lidos como 0.
//   4. Registradores somente leitura (AES_STATUS, VERSION, SYSTEM_STATUS) nao
//      alterados por escrita; AES_STATUS reflete as entradas de status.
//   5. START write-one-pulse: o_start dura exatamente um ciclo de clk e START
//      e lido como 0.
//   6. Endereco nao mapeado: escrita ignorada e leitura igual a 0.
//   7. PLL (passos 8 e 9 do modelo de programacao, BG §9): para cada divisor
//      (/1, /2, /4, /8), sys_clk parado com o PLL desabilitado, PLL_LOCKED
//      lido via SPI apos o enable, periodo do sys_clk correto e PLL_LOCKED
//      volta a 0 ao desabilitar.

module minisoc_spi_tb;

    localparam real CLK_HALF  = 0.25;   // clk de 2 GHz
    localparam real SCLK_HALF = 20.0;   // spi_sclk de 25 MHz

    localparam logic [5:0] ADDR_KEY0        = 6'h00;
    localparam logic [5:0] ADDR_COUNTER_HI  = 6'h08;
    localparam logic [5:0] ADDR_COUNTER_LO  = 6'h09;
    localparam logic [5:0] ADDR_NUM_BLOCKS  = 6'h0A;
    localparam logic [5:0] ADDR_AES_CONTROL = 6'h0B;
    localparam logic [5:0] ADDR_AES_STATUS  = 6'h0C;
    localparam logic [5:0] ADDR_VERSION     = 6'h0D;
    localparam logic [5:0] ADDR_SYS_CONTROL = 6'h0E;
    localparam logic [5:0] ADDR_SYS_STATUS  = 6'h0F;
    localparam logic [5:0] ADDR_NOP         = 6'h3F;

    localparam logic [31:0] VERSION_EXP = 32'h0001_0000;

    logic         clk = 1'b0;
    logic         rst_n;
    logic         spi_sclk, spi_cs_n, spi_mosi, spi_miso;

    logic [127:0] key, iv;
    logic [63:0]  counter;
    logic [31:0]  num_blocks;
    logic [2:0]   mode;
    logic         decrypt, start;
    logic         busy, done, error;
    logic [8:0]   blocks_done;
    logic         mem_sel_aes, pll_enable, pll_locked, sys_clk;
    logic [1:0]   pll_div_sel;

    minisoc_spi u_spi (
        .clk           (clk),
        .rst_n         (rst_n),
        .spi_sclk      (spi_sclk),
        .spi_cs_n      (spi_cs_n),
        .spi_mosi      (spi_mosi),
        .spi_miso      (spi_miso),
        .o_key         (key),
        .o_iv          (iv),
        .o_counter     (counter),
        .o_num_blocks  (num_blocks),
        .o_mode        (mode),
        .o_decrypt     (decrypt),
        .o_start       (start),
        .i_busy        (busy),
        .i_done        (done),
        .i_error       (error),
        .i_blocks_done (blocks_done),
        .o_mem_sel_aes (mem_sel_aes),
        .o_pll_enable  (pll_enable),
        .o_pll_div_sel (pll_div_sel),
        .i_pll_locked  (pll_locked)
    );

    minisoc_pll_mock u_pll (
        .clk       (clk),
        .rst_n     (rst_n),
        .i_enable  (pll_enable),
        .i_div_sel (pll_div_sel),
        .o_sys_clk (sys_clk),
        .o_locked  (pll_locked)
    );

    always #(CLK_HALF) clk = ~clk;

    int errors = 0;
    int checks = 0;

    task automatic check32(input string what, input logic [31:0] got, input logic [31:0] exp);
        checks++;
        if (got !== exp) begin
            $error("%s: obtido 32'h%08h, esperado 32'h%08h", what, got, exp);
            errors++;
        end
    endtask

    task automatic check_true(input string what, input bit cond);
        checks++;
        if (!cond) begin
            $error("%s", what);
            errors++;
        end
    endtask

    // ---------------- Mestre SPI (Mode 0) ----------------

    task automatic spi_xfer(input logic [39:0] tx, output logic [39:0] rx);
        spi_cs_n = 1'b0;
        #(SCLK_HALF);
        for (int i = 39; i >= 0; i--) begin
            spi_mosi = tx[i];
            #(SCLK_HALF);
            spi_sclk = 1'b1;          // borda de subida: escravo amostra MOSI,
            rx[i]    = spi_miso;      // mestre amostra MISO
            #(SCLK_HALF);
            spi_sclk = 1'b0;          // borda de descida: escravo muda MISO
        end
        #(SCLK_HALF);
        spi_cs_n = 1'b1;
        spi_mosi = 1'b0;
        #(4 * SCLK_HALF);             // intervalo entre quadros
    endtask

    task automatic spi_write(input logic [5:0] addr, input logic [31:0] data);
        logic [39:0] rx;
        spi_xfer({1'b0, addr, 1'b0, data}, rx);
    endtask

    task automatic spi_read(input logic [5:0] addr, output logic [31:0] data);
        logic [39:0] rx;
        spi_xfer({1'b1, addr, 1'b0, 32'd0}, rx);       // seleciona o endereco
        spi_xfer({1'b1, ADDR_NOP, 1'b0, 32'd0}, rx);   // fase de retorno
        checks++;
        if (rx[39:32] !== 8'h00) begin
            $error("leitura de 6'h%02h: bits 39:32 da resposta = 8'h%02h", addr, rx[39:32]);
            errors++;
        end
        data = rx[31:0];
    endtask

    task automatic read_check(input string what, input logic [5:0] addr, input logic [31:0] exp);
        logic [31:0] d;
        spi_read(addr, d);
        check32(what, d, exp);
    endtask

    // Valor esperado na leitura de um registrador R/W apos escrever "data"
    function automatic logic [31:0] rw_mask(input logic [5:0] addr, input logic [31:0] data);
        case (addr)
            ADDR_AES_CONTROL: return data & 32'h0000_001E;   // START lido como 0
            ADDR_SYS_CONTROL: return data & 32'h0000_000F;
            default:          return data;
        endcase
    endfunction

    // Saida de configuracao correspondente a cada registrador R/W
    function automatic logic [31:0] cfg_out(input logic [5:0] addr);
        case (addr)
            6'h00: return key[127:96];
            6'h01: return key[95:64];
            6'h02: return key[63:32];
            6'h03: return key[31:0];
            6'h04: return iv[127:96];
            6'h05: return iv[95:64];
            6'h06: return iv[63:32];
            6'h07: return iv[31:0];
            6'h08: return counter[63:32];
            6'h09: return counter[31:0];
            6'h0A: return num_blocks;
            6'h0B: return {27'd0, mode, decrypt, 1'b0};
            6'h0E: return {28'd0, pll_div_sel, pll_enable, mem_sel_aes};
            default: return 32'hDEAD_BEEF;
        endcase
    endfunction

    // ---------------- Testes ----------------

    int sys_clk_edges;

    // Mede o periodo do sys_clk entre duas bordas de subida
    task automatic measure_sys_clk(output real period);
        realtime t0;
        @(posedge sys_clk);
        t0 = $realtime;
        @(posedge sys_clk);
        period = $realtime - t0;
    endtask

    task automatic test_pll(input logic [1:0] div);
        logic [31:0] d;
        int          polls;
        real         period;
        real         exp_period;
        string       name;

        name       = $sformatf("PLL /%0d", 1 << div);
        exp_period = 2.0 * CLK_HALF * (1 << div);

        // Desabilitado: locked = 0 e sys_clk parado
        spi_write(ADDR_SYS_CONTROL, {28'd0, div, 1'b0, 1'b0});
        read_check({name, ": PLL_LOCKED com PLL desabilitado"}, ADDR_SYS_STATUS, 32'd0);
        sys_clk_edges = 0;
        #(200.0);
        check_true({name, ": sys_clk deve ficar parado com o PLL desabilitado"}, sys_clk_edges == 0);

        // Habilita e aguarda PLL_LOCKED via SPI (passos 8 e 9 da §9)
        spi_write(ADDR_SYS_CONTROL, {28'd0, div, 1'b1, 1'b0});
        polls = 0;
        do begin
            spi_read(ADDR_SYS_STATUS, d);
            polls++;
        end while (d[0] !== 1'b1 && polls < 20);
        check_true({name, ": PLL_LOCKED nao subiu"}, d[0] === 1'b1);

        // Periodo do sys_clk (so faz sentido com o PLL travado)
        if (d[0] === 1'b1) begin
            measure_sys_clk(period);
            checks++;
            if (period < exp_period - 0.001 || period > exp_period + 0.001) begin
                $error("%s: periodo do sys_clk = %0.3f ns, esperado %0.3f ns", name, period, exp_period);
                errors++;
            end else begin
                $display("  %s: travou; periodo do sys_clk = %0.3f ns", name, period);
            end
        end

        // Desabilita: locked volta a 0
        spi_write(ADDR_SYS_CONTROL, {28'd0, div, 1'b0, 1'b0});
        read_check({name, ": PLL_LOCKED apos desabilitar"}, ADDR_SYS_STATUS, 32'd0);
    endtask

    logic [5:0]  rw_regs [0:12];
    logic [31:0] pattern;
    logic [31:0] d;
    int          start_cycles;

    // Contador de ciclos de clk com o_start em 1
    always @(posedge clk) if (start) start_cycles++;

    // Contador de bordas de subida do sys_clk
    always @(posedge sys_clk) sys_clk_edges++;

    initial begin
        $display("=== minisoc_spi_tb ===");

        for (int i = 0; i <= 10; i++) rw_regs[i] = i[5:0];   // KEY0..NUM_BLOCKS
        rw_regs[11] = ADDR_AES_CONTROL;
        rw_regs[12] = ADDR_SYS_CONTROL;

        spi_sclk     = 1'b0;
        spi_cs_n     = 1'b1;
        spi_mosi     = 1'b0;
        busy         = 1'b0;
        done         = 1'b0;
        error        = 1'b0;
        blocks_done  = 9'd0;
        start_cycles  = 0;
        sys_clk_edges = 0;
        rst_n         = 1'b0;
        #(20.0);
        rst_n = 1'b1;
        #(20.0);

        // 1. Valores de reset
        for (int i = 0; i <= 12; i++)
            read_check($sformatf("reset: registrador 6'h%02h", rw_regs[i]), rw_regs[i], 32'd0);
        read_check("reset: AES_STATUS",    ADDR_AES_STATUS, 32'd0);
        read_check("reset: VERSION",       ADDR_VERSION,    VERSION_EXP);
        read_check("reset: SYSTEM_STATUS", ADDR_SYS_STATUS, 32'd0);

        // 2 e 3. Escrita e leitura dos registradores R/W, dois padroes.
        //        SYSTEM_CONTROL e escrito com PLL_ENABLE = 0 (o PLL e testado a parte).
        for (int p = 0; p < 2; p++) begin
            for (int i = 0; i <= 12; i++) begin
                pattern = (p == 0) ? (32'hA5C3_0F00 ^ {26'd0, rw_regs[i]})
                                   : (32'h5A3C_F0FF ^ {26'd0, rw_regs[i]});
                if (rw_regs[i] == ADDR_SYS_CONTROL) pattern[1] = 1'b0;
                if (rw_regs[i] == ADDR_AES_CONTROL) pattern[0] = 1'b0;
                spi_write(rw_regs[i], pattern);
            end
            for (int i = 0; i <= 12; i++) begin
                pattern = (p == 0) ? (32'hA5C3_0F00 ^ {26'd0, rw_regs[i]})
                                   : (32'h5A3C_F0FF ^ {26'd0, rw_regs[i]});
                if (rw_regs[i] == ADDR_SYS_CONTROL) pattern[1] = 1'b0;
                if (rw_regs[i] == ADDR_AES_CONTROL) pattern[0] = 1'b0;
                read_check($sformatf("padrao %0d: leitura de 6'h%02h", p, rw_regs[i]),
                           rw_regs[i], rw_mask(rw_regs[i], pattern));
                check32($sformatf("padrao %0d: saida de configuracao de 6'h%02h", p, rw_regs[i]),
                        cfg_out(rw_regs[i]), rw_mask(rw_regs[i], pattern));
            end
        end

        // 4. Registradores somente leitura
        busy        = 1'b1;
        done        = 1'b0;
        error       = 1'b1;
        blocks_done = 9'h155;
        spi_write(ADDR_AES_STATUS, 32'hFFFF_FFFF);
        spi_write(ADDR_VERSION,    32'hFFFF_FFFF);
        spi_write(ADDR_SYS_STATUS, 32'hFFFF_FFFF);
        read_check("AES_STATUS reflete o status e ignora escrita", ADDR_AES_STATUS,
                   {20'd0, 9'h155, 1'b1, 1'b0, 1'b1});
        read_check("VERSION ignora escrita",       ADDR_VERSION,    VERSION_EXP);
        read_check("SYSTEM_STATUS ignora escrita", ADDR_SYS_STATUS, 32'd0);
        busy        = 1'b0;
        done        = 1'b1;
        error       = 1'b0;
        blocks_done = 9'h100;
        read_check("AES_STATUS com DONE e BLOCKS_DONE = 256", ADDR_AES_STATUS,
                   {20'd0, 9'h100, 1'b0, 1'b1, 1'b0});

        // 5. START write-one-pulse
        start_cycles = 0;
        spi_write(ADDR_AES_CONTROL, {27'd0, 3'b101, 1'b1, 1'b1});   // MODE=CTR, DECRYPT, START
        checks++;
        if (start_cycles != 1) begin
            $error("START: o_start ficou em 1 por %0d ciclos de clk (esperado 1)", start_cycles);
            errors++;
        end
        read_check("START lido como 0", ADDR_AES_CONTROL, {27'd0, 3'b101, 1'b1, 1'b0});
        check_true("MODE e DECRYPT nas saidas", mode == 3'b101 && decrypt == 1'b1);
        start_cycles = 0;
        spi_write(ADDR_AES_CONTROL, 32'd0);
        check_true("escrita com START = 0 nao gera pulso", start_cycles == 0);

        // 6. Endereco nao mapeado
        spi_write(6'h10, 32'h1234_5678);
        read_check("endereco nao mapeado 6'h10", 6'h10, 32'd0);
        read_check("KEY0 inalterado apos escrita nao mapeada", ADDR_KEY0,
                   32'h5A3C_F0FF ^ 32'h0000_0000);

        // 7. PLL nos quatro divisores
        for (int div = 0; div < 4; div++) test_pll(div[1:0]);

        if (errors != 0)
            $fatal(1, "FAIL: %0d de %0d verificacoes falharam", errors, checks);

        $display("PASS: SPI, banco de registradores e PLL mock (%0d verificacoes)", checks);
        $finish;
    end

    initial begin
        #(2_000_000.0);
        $fatal(1, "FAIL: timeout");
    end

endmodule
