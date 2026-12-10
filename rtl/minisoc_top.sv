`timescale 1ns/1ps

// Topo do MiniSoC AES (Block Guide §2 e §3).
//
// Integra o front-end SPI com o banco de registradores (minisoc_spi), o PLL
// mock (minisoc_pll_mock), o AES engine (minisoc_aes_top) e a memoria
// compartilhada (minisoc_memory). As interfaces de topo sao exatamente as do
// BG §3.
//
// Dominios de clock (microarquitetura, secao 5):
//   clk      : 2 GHz, always-on -> banco de registradores, PLL, sincronizadores
//   sys_clk  : saida do PLL      -> AES engine e memoria (MEM_SEL_AES = 1)
//   spi_sclk : interface SPI     -> deslocamento do quadro (dentro do minisoc_spi)
//   mem_clk  : interface MEMORY DATA -> memoria (MEM_SEL_AES = 0)
//
// Travessias implementadas aqui:
//   clk -> sys_clk : START por toggle (2 FFs + deteccao de borda); configuracao
//                    quase-estatica (capturada pelo engine no START).
//   sys_clk -> clk : BUSY, DONE e ERROR por 2 FFs; BLOCKS_DONE em codigo Gray,
//                    2 FFs e filtro de estabilidade (so atualiza quando duas
//                    amostras seguidas coincidem).
//   mem_clk x sys_clk : sem travessia de dados; o mux de ownership da memoria
//                    seleciona clock, endereco, dado e write-enable.
//
// Reset (microarquitetura, secao 6.2):
//   - dominio clk: ativacao assincrona por rst_n, liberacao sincronizada (2 FFs);
//   - dominio sys_clk: em reset enquanto rst_n = 0 ou o PLL nao travou; apos o
//     lock, liberado depois de 4 ciclos de sys_clk [Duvida 14];
//   - a memoria nao tem reset (BG §3).
//
// START so e repassado ao engine com MEM_SEL_AES = 1 e o PLL travado; caso
// contrario e ignorado [Duvida 12].

module minisoc_top (
    // CLK e RESET
    input  logic        clk,
    input  logic        rst_n,

    // SPI
    input  logic        spi_sclk,
    input  logic        spi_cs_n,
    input  logic        spi_mosi,
    output logic        spi_miso,

    // MEMORY DATA
    input  logic        mem_clk,
    input  logic [31:0] mem_i_data,
    input  logic        mem_i_wr_en,
    input  logic [9:0]  mem_i_addr,
    output logic [31:0] mem_o_data
);

    // ---------------- Reset do dominio clk ----------------

    logic [1:0] rst_clk_q;
    logic       rst_clk_n;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rst_clk_q <= 2'b00;
        end else begin
            rst_clk_q <= {rst_clk_q[0], 1'b1};
        end
    end

    assign rst_clk_n = rst_clk_q[1];

    // ---------------- SPI e banco de registradores ----------------

    logic [127:0] cfg_key;
    logic [127:0] cfg_iv;
    logic [63:0]  cfg_counter;
    logic [31:0]  cfg_num_blocks;
    logic [2:0]   cfg_mode;
    logic         cfg_decrypt;
    logic         reg_start;
    logic         mem_sel_aes;
    logic         pll_enable;
    logic [1:0]   pll_div_sel;
    logic         pll_locked;

    logic         st_busy_clk;
    logic         st_done_clk;
    logic         st_error_clk;
    logic [8:0]   st_blocks_done_clk;

    minisoc_spi u_spi (
        .clk           (clk),
        .rst_n         (rst_clk_n),
        .spi_sclk      (spi_sclk),
        .spi_cs_n      (spi_cs_n),
        .spi_mosi      (spi_mosi),
        .spi_miso      (spi_miso),
        .o_key         (cfg_key),
        .o_iv          (cfg_iv),
        .o_counter     (cfg_counter),
        .o_num_blocks  (cfg_num_blocks),
        .o_mode        (cfg_mode),
        .o_decrypt     (cfg_decrypt),
        .o_start       (reg_start),
        .i_busy        (st_busy_clk),
        .i_done        (st_done_clk),
        .i_error       (st_error_clk),
        .i_blocks_done (st_blocks_done_clk),
        .o_mem_sel_aes (mem_sel_aes),
        .o_pll_enable  (pll_enable),
        .o_pll_div_sel (pll_div_sel),
        .i_pll_locked  (pll_locked)
    );

    // ---------------- PLL mock ----------------

    logic sys_clk;

    minisoc_pll_mock u_pll (
        .clk       (clk),
        .rst_n     (rst_clk_n),
        .i_enable  (pll_enable),
        .i_div_sel (pll_div_sel),
        .o_sys_clk (sys_clk),
        .o_locked  (pll_locked)
    );

    // ---------------- Reset do dominio sys_clk ----------------
    //
    // Pedido de reset registrado em clk (rst_n e lock) e cadeia de 4 FFs em
    // sys_clk: ativacao assincrona, liberacao 4 ciclos apos o lock.

    logic       sys_run_q;            // dominio clk: 1 = sys_clk pode sair do reset
    logic [3:0] rst_sys_q;
    logic       rst_sys_n;

    always_ff @(posedge clk or negedge rst_clk_n) begin
        if (!rst_clk_n) begin
            sys_run_q <= 1'b0;
        end else begin
            sys_run_q <= pll_locked;
        end
    end

    always_ff @(posedge sys_clk or negedge sys_run_q) begin
        if (!sys_run_q) begin
            rst_sys_q <= 4'b0000;
        end else begin
            rst_sys_q <= {rst_sys_q[2:0], 1'b1};
        end
    end

    assign rst_sys_n = rst_sys_q[3];

    // ---------------- START: clk -> sys_clk (toggle) ----------------

    logic       start_tgl_q;          // dominio clk
    logic [2:0] start_sync_q;         // dominio sys_clk
    logic [1:0] start_arm_q;          // espera a cadeia assentar apos o reset
    logic       aes_start;

    always_ff @(posedge clk or negedge rst_clk_n) begin
        if (!rst_clk_n) begin
            start_tgl_q <= 1'b0;
        end else if (reg_start && mem_sel_aes && pll_locked) begin
            start_tgl_q <= !start_tgl_q;
        end
    end

    always_ff @(posedge sys_clk or negedge rst_sys_n) begin
        if (!rst_sys_n) begin
            start_sync_q <= 3'b000;
            start_arm_q  <= 2'd0;
        end else begin
            start_sync_q <= {start_sync_q[1:0], start_tgl_q};
            if (start_arm_q != 2'd3) begin
                start_arm_q <= start_arm_q + 2'd1;
            end
        end
    end

    // Apos o reset a cadeia parte de 0 e copia o nivel atual do toggle; a
    // diferenca nesse intervalo nao e um START e e descartada.
    assign aes_start = (start_sync_q[2] ^ start_sync_q[1]) && (start_arm_q == 2'd3);

    // ---------------- AES engine ----------------

    logic        aes_busy;
    logic        aes_done;
    logic        aes_error;
    logic [8:0]  aes_blocks_done;
    logic [9:0]  aes_mem_addr;
    logic [31:0] aes_mem_wdata;
    logic        aes_mem_we;
    logic [31:0] aes_mem_rdata;

    minisoc_aes_top u_aes (
        .clk           (sys_clk),
        .rst_n         (rst_sys_n),
        .i_start       (aes_start),
        .i_key         (cfg_key),
        .i_iv          (cfg_iv),
        .i_counter     (cfg_counter),
        .i_num_blocks  (cfg_num_blocks),
        .i_mode        (cfg_mode),
        .i_decrypt     (cfg_decrypt),
        .o_mem_addr    (aes_mem_addr),
        .o_mem_wdata   (aes_mem_wdata),
        .o_mem_we      (aes_mem_we),
        .i_mem_rdata   (aes_mem_rdata),
        .o_busy        (aes_busy),
        .o_done        (aes_done),
        .o_error       (aes_error),
        .o_blocks_done (aes_blocks_done)
    );

    // ---------------- Status: sys_clk -> clk ----------------

    // BLOCKS_DONE em Gray, registrado em sys_clk
    logic [8:0] bd_gray_q;

    always_ff @(posedge sys_clk or negedge rst_sys_n) begin
        if (!rst_sys_n) begin
            bd_gray_q <= 9'd0;
        end else begin
            bd_gray_q <= aes_blocks_done ^ (aes_blocks_done >> 1);
        end
    end

    logic [2:0] st_sync1_q, st_sync2_q;      // {error, done, busy}
    logic [8:0] bd_sync1_q, bd_sync2_q, bd_prev_q;
    logic [8:0] bd_bin;

    always_ff @(posedge clk or negedge rst_clk_n) begin
        if (!rst_clk_n) begin
            st_sync1_q <= 3'b000;
            st_sync2_q <= 3'b000;
            bd_sync1_q <= 9'd0;
            bd_sync2_q <= 9'd0;
            bd_prev_q  <= 9'd0;
        end else begin
            st_sync1_q <= {aes_error, aes_done, aes_busy};
            st_sync2_q <= st_sync1_q;
            bd_sync1_q <= bd_gray_q;
            bd_sync2_q <= bd_sync1_q;
            bd_prev_q  <= bd_sync2_q;
        end
    end

    // Gray -> binario
    always_comb begin
        bd_bin[8] = bd_prev_q[8];
        for (int i = 7; i >= 0; i--) begin
            bd_bin[i] = bd_bin[i+1] ^ bd_prev_q[i];
        end
    end

    // Filtro de estabilidade: BLOCKS_DONE muda no maximo uma vez a cada ~22
    // ciclos de sys_clk (>= 22 ciclos de clk); so e repassado quando duas
    // amostras seguidas coincidem. Cobre tambem a volta a 0 no START, que muda
    // varios bits de uma vez.
    logic [8:0] bd_clk_q;

    always_ff @(posedge clk or negedge rst_clk_n) begin
        if (!rst_clk_n) begin
            bd_clk_q <= 9'd0;
        end else if (bd_sync2_q == bd_prev_q) begin
            bd_clk_q <= bd_bin;
        end
    end

    assign st_busy_clk        = st_sync2_q[0];
    assign st_done_clk        = st_sync2_q[1];
    assign st_error_clk       = st_sync2_q[2];
    assign st_blocks_done_clk = bd_clk_q;

    // ---------------- Memoria compartilhada ----------------

    minisoc_memory u_mem (
        .i_mem_sel_aes (mem_sel_aes),
        .mem_clk       (mem_clk),
        .mem_i_addr    (mem_i_addr),
        .mem_i_data    (mem_i_data),
        .mem_i_wr_en   (mem_i_wr_en),
        .mem_o_data    (mem_o_data),
        .sys_clk       (sys_clk),
        .i_aes_addr    (aes_mem_addr),
        .i_aes_wdata   (aes_mem_wdata),
        .i_aes_we      (aes_mem_we),
        .o_aes_rdata   (aes_mem_rdata)
    );

endmodule
