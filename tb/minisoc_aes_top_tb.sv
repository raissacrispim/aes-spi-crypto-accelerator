`timescale 1ns/1ps

// Testbench autoverificavel do AES engine (minisoc_aes_top) com a memoria
// compartilhada (minisoc_memory).
//
// Vetores: tb/vectors/aes_top_vectors.hex, gerados pelo modelo de referencia
// em Python (tb/ref/gen_aes_top_vectors.py). Cada caso traz a configuracao,
// os blocos de entrada e os blocos esperados.
//
// Verificacoes:
//   1. ECB, CBC e CTR, cifra e decifra, com 1, 2 e 256 blocos (18 casos):
//      a memoria e carregada pela interface externa (mem_clk), o AES processa
//      os blocos in-place (sys_clk) e o resultado e lido de volta e comparado
//      com o modelo. Tambem: ERROR = 0, BLOCKS_DONE = NUM_BLOCKS, BUSY = 0,
//      e a palavra logo apos o ultimo bloco nao e alterada.
//   2. Configuracoes invalidas (NUM_BLOCKS = 0, 257 e 2^32-1; MODE 010, 011,
//      100, 110 e 111): ERROR = 1, DONE = 1, BLOCKS_DONE = 0 e memoria intacta.
//   3. Uma operacao valida apos um erro limpa ERROR.
//   4. START com BUSY = 1 e ignorado; DONE fica em 1 ate o proximo START.
//   5. BUSY sobe no ciclo seguinte ao START; BLOCKS_DONE nunca decresce.

module minisoc_aes_top_tb;

    localparam int NVEC = 12667;

    logic         sys_clk = 1'b0;
    logic         mem_clk = 1'b0;
    logic         rst_n;

    // Configuracao do AES
    logic         start;
    logic [127:0] key, iv;
    logic [63:0]  counter;
    logic [31:0]  num_blocks;
    logic [2:0]   mode;
    logic         decrypt;
    logic         busy, done, error;
    logic [8:0]   blocks_done;

    // Memoria
    logic         mem_sel_aes;
    logic [9:0]   mem_addr;
    logic [31:0]  mem_wdata;
    logic         mem_wr_en;
    logic [31:0]  mem_rdata;
    logic [9:0]   aes_addr;
    logic [31:0]  aes_wdata, aes_rdata;
    logic         aes_we;

    minisoc_memory u_mem (
        .i_mem_sel_aes (mem_sel_aes),
        .mem_clk       (mem_clk),
        .mem_i_addr    (mem_addr),
        .mem_i_data    (mem_wdata),
        .mem_i_wr_en   (mem_wr_en),
        .mem_o_data    (mem_rdata),
        .sys_clk       (sys_clk),
        .i_aes_addr    (aes_addr),
        .i_aes_wdata   (aes_wdata),
        .i_aes_we      (aes_we),
        .o_aes_rdata   (aes_rdata)
    );

    minisoc_aes_top u_dut (
        .clk           (sys_clk),
        .rst_n         (rst_n),
        .i_start       (start),
        .i_key         (key),
        .i_iv          (iv),
        .i_counter     (counter),
        .i_num_blocks  (num_blocks),
        .i_mode        (mode),
        .i_decrypt     (decrypt),
        .o_mem_addr    (aes_addr),
        .o_mem_wdata   (aes_wdata),
        .o_mem_we      (aes_we),
        .i_mem_rdata   (aes_rdata),
        .o_busy        (busy),
        .o_done        (done),
        .o_error       (error),
        .o_blocks_done (blocks_done)
    );

    always #5 sys_clk = ~sys_clk;   // 100 MHz (escala de simulacao)
    always #7 mem_clk = ~mem_clk;   // clock independente da interface externa

    int errors = 0;
    int checks = 0;

    task automatic check(input string what, input logic [31:0] got, input logic [31:0] exp);
        checks++;
        if (got !== exp) begin
            $error("%s\n    obtido   : %08h\n    esperado : %08h", what, got, exp);
            errors++;
        end
    endtask

    // ---------------- Interface externa da memoria (mem_clk) ----------------

    task automatic mem_write(input logic [9:0] addr, input logic [31:0] data);
        @(negedge mem_clk);
        mem_addr  = addr;
        mem_wdata = data;
        mem_wr_en = 1'b1;
        @(negedge mem_clk);
        mem_wr_en = 1'b0;
    endtask

    task automatic mem_read(input logic [9:0] addr, output logic [31:0] data);
        @(negedge mem_clk);
        mem_addr  = addr;
        mem_wr_en = 1'b0;
        @(negedge mem_clk);          // dado registrado na borda de subida
        data = mem_rdata;
    endtask

    // ---------------- Controle do AES (sys_clk) ----------------

    task automatic pulse_start();
        @(negedge sys_clk);
        start = 1'b1;
        @(negedge sys_clk);
        start = 1'b0;
    endtask

    task automatic wait_done(input int max_cycles, output int cycles);
        cycles = 0;
        while (!done && cycles < max_cycles) begin
            @(posedge sys_clk);
            cycles++;
        end
        if (!done) begin
            $error("timeout esperando DONE");
            errors++;
        end
        @(negedge sys_clk);
    endtask

    // BLOCKS_DONE nunca decresce durante uma operacao
    logic [8:0] last_blocks_done = '0;
    always @(posedge sys_clk) begin
        if (busy && blocks_done < last_blocks_done) begin
            $error("BLOCKS_DONE decresceu: %0d -> %0d", last_blocks_done, blocks_done);
            errors++;
        end
        last_blocks_done <= busy ? blocks_done : '0;
    end

    // ---------------- Vetores ----------------

    logic [31:0] vec [0:NVEC-1];

    // Executa uma operacao valida e confere o resultado
    task automatic run_case(input int c, inout int p, output int cycles);
        logic [31:0] m, d, n, w, sentinel;
        int in_p, exp_p;
        string tag;

        m = vec[p]; d = vec[p+1]; n = vec[p+2];
        tag = $sformatf("caso %0d (MODE=%03b DECRYPT=%0d N=%0d)", c, m[2:0], d[0], n);

        // Carga da memoria pela interface externa
        mem_sel_aes = 1'b0;
        in_p  = p + 13;
        exp_p = in_p + 4 * n;
        for (int i = 0; i < 4 * n; i++) mem_write(i[9:0], vec[in_p + i]);
        sentinel = 32'hA5A5_0000 | c;
        if (n < 256) mem_write(10'(4 * n), sentinel);

        // Configuracao e START
        @(negedge sys_clk);
        mode       = m[2:0];
        decrypt    = d[0];
        num_blocks = n;
        key        = {vec[p+3], vec[p+4], vec[p+5], vec[p+6]};
        iv         = {vec[p+7], vec[p+8], vec[p+9], vec[p+10]};
        counter    = {vec[p+11], vec[p+12]};
        mem_sel_aes = 1'b1;
        pulse_start();
        check({tag, ": BUSY apos START"}, busy, 1'b1);
        check({tag, ": DONE limpo no START"}, done, 1'b0);
        wait_done(30 * 256 + 100, cycles);
        check({tag, ": ERROR"}, error, 1'b0);
        check({tag, ": BUSY no fim"}, busy, 1'b0);
        check({tag, ": BLOCKS_DONE"}, blocks_done, n);

        // Leitura e comparacao
        mem_sel_aes = 1'b0;
        for (int i = 0; i < 4 * n; i++) begin
            mem_read(i[9:0], w);
            check($sformatf("%s: bloco %0d palavra %0d", tag, i / 4, i % 4), w, vec[exp_p + i]);
        end
        if (n < 256) begin
            mem_read(10'(4 * n), w);
            check({tag, ": palavra apos o ultimo bloco"}, w, sentinel);
        end
        p = exp_p + 4 * n;
    endtask

    // Operacao invalida: ERROR e DONE, sem acesso a memoria
    task automatic run_invalid(input logic [2:0] m, input logic [31:0] n);
        logic [31:0] w;
        int cycles;
        string tag;
        tag = $sformatf("invalido (MODE=%03b N=%0d)", m, n);

        mem_sel_aes = 1'b0;
        for (int i = 0; i < 8; i++) mem_write(i[9:0], 32'hC0DE_0000 + i);
        @(negedge sys_clk);
        mode        = m;
        decrypt     = 1'b0;
        num_blocks  = n;
        mem_sel_aes = 1'b1;
        pulse_start();
        wait_done(50, cycles);
        check({tag, ": ERROR"}, error, 1'b1);
        check({tag, ": DONE"}, done, 1'b1);
        check({tag, ": BUSY"}, busy, 1'b0);
        check({tag, ": BLOCKS_DONE"}, blocks_done, 9'd0);
        mem_sel_aes = 1'b0;
        for (int i = 0; i < 8; i++) begin
            mem_read(i[9:0], w);
            check($sformatf("%s: memoria intacta [%0d]", tag, i), w, 32'hC0DE_0000 + i);
        end
    endtask

    initial begin : main
        int p, ncases, cycles, p_case1, p_case7;
        logic [31:0] w;

        $readmemh("tb/vectors/aes_top_vectors.hex", vec);

        rst_n = 1'b0;
        start = 1'b0; key = '0; iv = '0; counter = '0;
        num_blocks = '0; mode = '0; decrypt = 1'b0;
        mem_sel_aes = 1'b0; mem_addr = '0; mem_wdata = '0; mem_wr_en = 1'b0;
        repeat (3) @(posedge sys_clk);
        @(negedge sys_clk);
        rst_n = 1'b1;

        check("reset: BUSY", busy, 1'b0);
        check("reset: DONE", done, 1'b0);
        check("reset: ERROR", error, 1'b0);

        // 1. Casos do modelo de referencia
        ncases = vec[0];
        p = 1;
        for (int c = 0; c < ncases; c++) begin
            if (c == 1) p_case1 = p;
            if (c == 7) p_case7 = p;
            run_case(c, p, cycles);
            $display("  caso %0d ok: %0d ciclos de sys_clk", c, cycles);
        end
        check("todos os vetores consumidos", p, NVEC);

        // 2. Configuracoes invalidas
        run_invalid(3'b000, 32'd0);
        run_invalid(3'b001, 32'd257);
        run_invalid(3'b101, 32'hFFFF_FFFF);
        run_invalid(3'b010, 32'd1);
        run_invalid(3'b011, 32'd1);
        run_invalid(3'b100, 32'd1);
        run_invalid(3'b110, 32'd1);
        run_invalid(3'b111, 32'd1);

        // 3. Operacao valida apos erro limpa ERROR (caso 1: ECB cifra, 2 blocos)
        p = p_case1;
        run_case(1, p, cycles);

        // 4. DONE fica em 1 ate o proximo START
        repeat (20) @(posedge sys_clk);
        @(negedge sys_clk);
        check("DONE sticky", done, 1'b1);

        // START com BUSY = 1 e ignorado: reexecuta o caso 7 (CBC cifra,
        // 2 blocos) e, durante a operacao, pede START com outra configuracao
        begin
            logic [31:0] n;
            int in_p, exp_p;
            p = p_case7;
            n = vec[p+2];
            in_p  = p + 13;
            exp_p = in_p + 4 * n;
            mem_sel_aes = 1'b0;
            for (int i = 0; i < 4 * n; i++) mem_write(i[9:0], vec[in_p + i]);
            @(negedge sys_clk);
            mode       = vec[p][2:0];
            decrypt    = vec[p+1][0];
            num_blocks = n;
            key        = {vec[p+3], vec[p+4], vec[p+5], vec[p+6]};
            iv         = {vec[p+7], vec[p+8], vec[p+9], vec[p+10]};
            counter    = {vec[p+11], vec[p+12]};
            mem_sel_aes = 1'b1;
            pulse_start();
            // Outra configuracao valida, que mudaria o resultado se fosse aceita
            @(negedge sys_clk);
            mode       = 3'b101;
            decrypt    = 1'b1;
            counter    = ~counter;
            num_blocks = 32'd1;
            key        = ~key;
            iv         = ~iv;
            // START mantido em 1 durante todo o primeiro bloco (todos os
            // estados) e depois pulsado a cada 3 ciclos ate o fim
            start = 1'b1;
            for (int k = 0; k < 100 && blocks_done == 0; k++) @(negedge sys_clk);
            start = 1'b0;
            for (int k = 0; k < 100 && busy; k++) begin
                pulse_start();
                @(negedge sys_clk);
            end
            check("START com BUSY: DONE", done, 1'b1);
            wait_done(200, cycles);
            check("START com BUSY: ERROR", error, 1'b0);
            check("START com BUSY: BLOCKS_DONE", blocks_done, n);
            repeat (5) @(negedge sys_clk);
            check("START com BUSY: nao reinicia", busy, 1'b0);
            mem_sel_aes = 1'b0;
            for (int i = 0; i < 4 * n; i++) begin
                mem_read(i[9:0], w);
                check($sformatf("START com BUSY: palavra %0d", i), w, vec[exp_p + i]);
            end
        end

        if (errors != 0) begin
            $fatal(1, "FAIL: %0d de %0d verificacoes falharam", errors, checks);
        end
        $display("PASS: AES engine ECB/CBC/CTR com memoria compartilhada (%0d verificacoes)", checks);
        $finish;
    end

    initial begin
        #20_000_000;
        $fatal(1, "FAIL: timeout");
    end

endmodule
