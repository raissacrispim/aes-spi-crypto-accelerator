`timescale 1ns/1ps

// Testbench de ponta a ponta do MiniSoC AES (minisoc_top).
//
// O DUT e acessado apenas pelas interfaces de topo do BG §3: SPI (mestre a
// 25 MHz) e MEMORY DATA (mem_clk de 200 MHz), com clk de 2 GHz.
//
// Cada operacao segue os 14 passos do modelo de programacao (BG §9):
//    1. MEM_SEL_AES = 0              8. divisor e PLL_ENABLE = 1
//    2. blocos na memoria            9. espera PLL_LOCKED
//    3. KEY                         10. MEM_SEL_AES = 1
//    4. IV                          11. START
//    5. COUNTER                     12. espera DONE, com ERROR = 0
//    6. NUM_BLOCKS                  13. MEM_SEL_AES = 0
//    7. MODE e DECRYPT              14. le o resultado
//
// Verificacoes:
//   1. Seis operacoes do modelo de referencia (tb/vectors/aes_top_vectors.hex):
//      ECB, CBC e CTR, cifra e decifra, com 1, 2 e 256 blocos, cada uma com
//      um divisor do PLL (/1, /2, /4, /8): resultado lido da memoria, ERROR,
//      DONE, BUSY e BLOCKS_DONE lidos via SPI.
//   2. Ao religar o PLL (sys_clk saindo do reset), nenhum START espurio.
//   3. Configuracao invalida (NUM_BLOCKS = 0): ERROR = 1 e DONE = 1 via SPI,
//      memoria intacta.
//   4. START com MEM_SEL_AES = 0 ou com o PLL desligado: ignorado.
//   5. Reset: valores iniciais dos registradores; a memoria nao e apagada.

module minisoc_top_tb;

    localparam real CLK_HALF  = 0.25;   // clk de 2 GHz
    localparam real SCLK_HALF = 20.0;   // spi_sclk de 25 MHz
    localparam real MCLK_HALF = 2.5;    // mem_clk de 200 MHz
    localparam int  NVEC      = 12667;

    localparam logic [5:0] ADDR_KEY0        = 6'h00;
    localparam logic [5:0] ADDR_IV0         = 6'h04;
    localparam logic [5:0] ADDR_COUNTER_HI  = 6'h08;
    localparam logic [5:0] ADDR_COUNTER_LO  = 6'h09;
    localparam logic [5:0] ADDR_NUM_BLOCKS  = 6'h0A;
    localparam logic [5:0] ADDR_AES_CONTROL = 6'h0B;
    localparam logic [5:0] ADDR_AES_STATUS  = 6'h0C;
    localparam logic [5:0] ADDR_VERSION     = 6'h0D;
    localparam logic [5:0] ADDR_SYS_CONTROL = 6'h0E;
    localparam logic [5:0] ADDR_SYS_STATUS  = 6'h0F;
    localparam logic [5:0] ADDR_NOP         = 6'h3F;

    logic        clk      = 1'b0;
    logic        rst_n;
    logic        spi_sclk = 1'b0;
    logic        spi_cs_n;
    logic        spi_mosi = 1'b0;
    logic        spi_miso;
    logic        mem_clk  = 1'b0;
    logic [31:0] mem_i_data;
    logic        mem_i_wr_en;
    logic [9:0]  mem_i_addr;
    logic [31:0] mem_o_data;

    minisoc_top u_dut (
        .clk         (clk),
        .rst_n       (rst_n),
        .spi_sclk    (spi_sclk),
        .spi_cs_n    (spi_cs_n),
        .spi_mosi    (spi_mosi),
        .spi_miso    (spi_miso),
        .mem_clk     (mem_clk),
        .mem_i_data  (mem_i_data),
        .mem_i_wr_en (mem_i_wr_en),
        .mem_i_addr  (mem_i_addr),
        .mem_o_data  (mem_o_data)
    );

    always #(CLK_HALF)  clk     = ~clk;
    always #(MCLK_HALF) mem_clk = ~mem_clk;

    int errors = 0;
    int checks = 0;

    task automatic check32(input string what, input logic [31:0] got, input logic [31:0] exp);
        checks++;
        if (got !== exp) begin
            $error("%s\n    obtido   : %08h\n    esperado : %08h", what, got, exp);
            errors++;
        end
    endtask

    // ---------------- Mestre SPI (Mode 0, MSB-first) ----------------

    task automatic spi_xfer(input logic [39:0] tx, output logic [39:0] rx);
        spi_cs_n = 1'b0;
        #(SCLK_HALF);
        for (int i = 39; i >= 0; i--) begin
            spi_mosi = tx[i];
            #(SCLK_HALF);
            spi_sclk = 1'b1;
            rx[i]    = spi_miso;
            #(SCLK_HALF);
            spi_sclk = 1'b0;
        end
        #(SCLK_HALF);
        spi_cs_n = 1'b1;
        spi_mosi = 1'b0;
        #(4 * SCLK_HALF);
    endtask

    task automatic spi_write(input logic [5:0] addr, input logic [31:0] data);
        logic [39:0] rx;
        spi_xfer({1'b0, addr, 1'b0, data}, rx);
    endtask

    task automatic spi_read(input logic [5:0] addr, output logic [31:0] data);
        logic [39:0] rx;
        spi_xfer({1'b1, addr, 1'b0, 32'd0}, rx);
        spi_xfer({1'b1, ADDR_NOP, 1'b0, 32'd0}, rx);
        data = rx[31:0];
    endtask

    // ---------------- Interface MEMORY DATA ----------------

    task automatic mem_write(input logic [9:0] addr, input logic [31:0] data);
        @(negedge mem_clk);
        mem_i_addr  = addr;
        mem_i_data  = data;
        mem_i_wr_en = 1'b1;
        @(negedge mem_clk);
        mem_i_wr_en = 1'b0;
    endtask

    task automatic mem_read(input logic [9:0] addr, output logic [31:0] data);
        @(negedge mem_clk);
        mem_i_addr  = addr;
        mem_i_wr_en = 1'b0;
        @(negedge mem_clk);
        data = mem_o_data;
    endtask

    // ---------------- Campos de registradores ----------------

    function automatic logic [31:0] sys_ctrl(input logic [1:0] div, input logic pll_en,
                                             input logic mem_sel);
        return {28'd0, div, pll_en, mem_sel};
    endfunction

    function automatic logic [31:0] aes_ctrl(input logic [2:0] mode, input logic decrypt,
                                             input logic start);
        return {27'd0, mode, decrypt, start};
    endfunction

    // AES_STATUS = {BLOCKS_DONE[11:3], ERROR[2], DONE[1], BUSY[0]}
    task automatic wait_done(input string tag, output logic [31:0] st);
        int n = 0;
        do begin
            spi_read(ADDR_AES_STATUS, st);
            n++;
        end while (!st[1] && n < 200);
        if (!st[1]) begin
            $error("%s: timeout esperando DONE", tag);
            errors++;
        end
    endtask

    task automatic wait_locked(input string tag);
        logic [31:0] st;
        int n = 0;
        do begin
            spi_read(ADDR_SYS_STATUS, st);
            n++;
        end while (!st[0] && n < 20);
        check32({tag, ": PLL_LOCKED"}, st, 32'd1);
    endtask

    // ---------------- Vetores ----------------

    logic [31:0] vec [0:NVEC-1];
    int          case_ptr [0:17];

    // Operacao completa pelos 14 passos do BG §9
    task automatic run_flow(input int c, input logic [1:0] div);
        int          p, in_p, exp_p;
        logic [31:0] m, d, n, w, st;
        string       tag;

        p = case_ptr[c];
        m = vec[p]; d = vec[p+1]; n = vec[p+2];
        in_p  = p + 13;
        exp_p = in_p + 4 * n;
        tag = $sformatf("caso %0d (MODE=%03b DECRYPT=%0d N=%0d, PLL /%0d)",
                        c, m[2:0], d[0], n, 1 << div);

        // 1. MEM_SEL_AES = 0 (e PLL desligado, para programar o divisor)
        spi_write(ADDR_SYS_CONTROL, sys_ctrl(div, 1'b0, 1'b0));
        // 2. blocos na memoria
        for (int i = 0; i < 4 * n; i++) mem_write(i[9:0], vec[in_p + i]);
        // 3-5. KEY, IV, COUNTER
        for (int i = 0; i < 4; i++) spi_write(ADDR_KEY0 + 6'(i), vec[p + 3 + i]);
        for (int i = 0; i < 4; i++) spi_write(ADDR_IV0 + 6'(i), vec[p + 7 + i]);
        spi_write(ADDR_COUNTER_HI, vec[p + 11]);
        spi_write(ADDR_COUNTER_LO, vec[p + 12]);
        // 6. NUM_BLOCKS
        spi_write(ADDR_NUM_BLOCKS, n);
        // 7. MODE e DECRYPT
        spi_write(ADDR_AES_CONTROL, aes_ctrl(m[2:0], d[0], 1'b0));
        // 8. divisor e PLL_ENABLE = 1
        spi_write(ADDR_SYS_CONTROL, sys_ctrl(div, 1'b1, 1'b0));
        // 9. espera PLL_LOCKED
        wait_locked(tag);
        // sys_clk saiu do reset: nenhum START espurio
        spi_read(ADDR_AES_STATUS, st);
        check32({tag, ": AES_STATUS apos o lock"}, st, 32'd0);
        // 10. MEM_SEL_AES = 1
        spi_write(ADDR_SYS_CONTROL, sys_ctrl(div, 1'b1, 1'b1));
        // 11. START
        spi_write(ADDR_AES_CONTROL, aes_ctrl(m[2:0], d[0], 1'b1));
        // 12. espera DONE, com ERROR = 0
        if (n == 256 && div == 2'b11) begin
            spi_read(ADDR_AES_STATUS, st);
            check32({tag, ": BUSY durante a operacao"}, {31'd0, st[0]}, 32'd1);
        end
        wait_done(tag, st);
        check32({tag, ": AES_STATUS no fim"}, st, {20'd0, n[8:0], 3'b010});
        // 13. MEM_SEL_AES = 0
        spi_write(ADDR_SYS_CONTROL, sys_ctrl(div, 1'b1, 1'b0));
        // 14. le o resultado
        for (int i = 0; i < 4 * n; i++) begin
            mem_read(i[9:0], w);
            check32($sformatf("%s: bloco %0d palavra %0d", tag, i / 4, i % 4), w, vec[exp_p + i]);
        end
        $display("  %s ok", tag);
    endtask

    initial begin : main
        int          p;
        logic [31:0] w, st, status_before;

        $readmemh("tb/vectors/aes_top_vectors.hex", vec);
        p = 1;
        for (int c = 0; c < vec[0]; c++) begin
            case_ptr[c] = p;
            p = p + 13 + 8 * vec[p + 2];
        end

        mem_i_data = '0; mem_i_wr_en = 1'b0; mem_i_addr = '0;
        // spi_cs_n inativo: os contadores do SPI tem reset assincrono por
        // spi_cs_n = 1, que no simulador precisa de um evento (x -> 1)
        spi_cs_n = 1'b0;
        #1;
        spi_cs_n = 1'b1;
        rst_n = 1'b0;
        #100;
        rst_n = 1'b1;
        #20;

        // 5. Valores de reset
        spi_read(ADDR_VERSION, w);     check32("reset: VERSION", w, 32'h0001_0000);
        spi_read(ADDR_SYS_STATUS, w);  check32("reset: SYS_STATUS", w, 32'd0);
        spi_read(ADDR_AES_STATUS, w);  check32("reset: AES_STATUS", w, 32'd0);
        spi_read(ADDR_SYS_CONTROL, w); check32("reset: SYS_CONTROL", w, 32'd0);

        // 1 e 2. Operacoes pelos 14 passos, com os quatro divisores
        run_flow(0,  2'b00);   // ECB cifra,   1 bloco,  /1
        run_flow(4,  2'b01);   // ECB decifra, 2 blocos, /2
        run_flow(7,  2'b10);   // CBC cifra,   2 blocos, /4
        run_flow(11, 2'b11);   // CBC decifra, 256 blocos, /8
        run_flow(14, 2'b00);   // CTR cifra,   256 blocos (wrap do contador), /1
        run_flow(16, 2'b01);   // CTR decifra, 2 blocos, /2

        // 3. Configuracao invalida: NUM_BLOCKS = 0
        for (int i = 0; i < 8; i++) mem_write(i[9:0], 32'hC0DE_0000 + i);
        spi_write(ADDR_NUM_BLOCKS, 32'd0);
        spi_write(ADDR_SYS_CONTROL, sys_ctrl(2'b01, 1'b1, 1'b1));
        spi_write(ADDR_AES_CONTROL, aes_ctrl(3'b000, 1'b0, 1'b1));
        wait_done("invalido", st);
        check32("invalido: AES_STATUS (ERROR e DONE)", st, 32'h0000_0006);
        spi_write(ADDR_SYS_CONTROL, sys_ctrl(2'b01, 1'b1, 1'b0));
        for (int i = 0; i < 8; i++) begin
            mem_read(i[9:0], w);
            check32($sformatf("invalido: memoria intacta [%0d]", i), w, 32'hC0DE_0000 + i);
        end

        // 4a. START com MEM_SEL_AES = 0: ignorado (DONE/ERROR anteriores mantidos)
        spi_write(ADDR_NUM_BLOCKS, 32'd2);
        spi_read(ADDR_AES_STATUS, status_before);
        spi_write(ADDR_AES_CONTROL, aes_ctrl(3'b000, 1'b0, 1'b1));
        repeat (3) spi_read(ADDR_AES_STATUS, st);
        check32("START com MEM_SEL_AES = 0: AES_STATUS", st, status_before);

        // 4b. START com o PLL desligado: ignorado, mesmo depois de religar
        spi_write(ADDR_SYS_CONTROL, sys_ctrl(2'b01, 1'b0, 1'b1));
        spi_read(ADDR_SYS_STATUS, w);
        check32("PLL desligado: SYS_STATUS", w, 32'd0);
        spi_write(ADDR_AES_CONTROL, aes_ctrl(3'b000, 1'b0, 1'b1));
        spi_write(ADDR_SYS_CONTROL, sys_ctrl(2'b01, 1'b1, 1'b1));
        wait_locked("PLL religado");
        repeat (3) spi_read(ADDR_AES_STATUS, st);
        check32("START com o PLL desligado: AES_STATUS", st, 32'd0);
        spi_write(ADDR_SYS_CONTROL, sys_ctrl(2'b01, 1'b1, 1'b0));
        for (int i = 0; i < 8; i++) begin
            mem_read(i[9:0], w);
            check32($sformatf("START ignorado: memoria intacta [%0d]", i), w, 32'hC0DE_0000 + i);
        end

        // 5. Reset nao apaga a memoria; registradores voltam ao valor inicial
        rst_n = 1'b0;
        #100;
        rst_n = 1'b1;
        #20;
        spi_read(ADDR_SYS_CONTROL, w); check32("apos reset: SYS_CONTROL", w, 32'd0);
        spi_read(ADDR_AES_STATUS, w);  check32("apos reset: AES_STATUS", w, 32'd0);
        spi_read(ADDR_NUM_BLOCKS, w);  check32("apos reset: NUM_BLOCKS", w, 32'd0);
        for (int i = 0; i < 8; i++) begin
            mem_read(i[9:0], w);
            check32($sformatf("apos reset: memoria mantida [%0d]", i), w, 32'hC0DE_0000 + i);
        end

        if (errors != 0) begin
            $fatal(1, "FAIL: %0d de %0d verificacoes falharam", errors, checks);
        end
        $display("PASS: MiniSoC de ponta a ponta pelos 14 passos do BG 9 (%0d verificacoes)", checks);
        $finish;
    end

    initial begin
        #50_000_000;
        $fatal(1, "FAIL: timeout");
    end

endmodule
