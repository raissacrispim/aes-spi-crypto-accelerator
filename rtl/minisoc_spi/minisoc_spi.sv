`timescale 1ns/1ps

// Front-end SPI e banco de registradores do MiniSoC AES (Block Guide §5 e §6).
//
// Protocolo (BG §5.1 e §5.2):
//   - SPI Mode 0 (CPOL = 0, CPHA = 0), MSB-first, spi_cs_n ativo em nivel baixo.
//   - MOSI amostrado na borda de subida de spi_sclk; MISO atualizado na descida.
//   - Quadro de 40 bits: RWb[39] | ADDR[38:33] | RSV[32] | DATA[31:0].
//   - Escrita: uma transacao (RWb = 0).
//   - Leitura: duas transacoes. A primeira (RWb = 1) seleciona o endereco; na
//     segunda (endereco NOP 0x3F) o valor lido e deslocado no MISO.
//     Hipotese [Duvida 16]: o valor ocupa os bits DATA[31:0] do quadro de
//     resposta; os bits 39:32 sao enviados como 0.
//
// Dominios de clock (microarquitetura §4 e §5):
//   - spi_sclk: registrador de deslocamento, contador de bits e MISO.
//   - clk (always-on): banco de registradores.
//   - Travessia spi_sclk -> clk: o quadro completo fica em frame_q e o evento
//     de fim de quadro e transportado por sincronizacao de toggle (BG §5.3).
//   - Travessia clk -> spi_sclk: rd_data_q e quase-estatico (escrito apos o
//     quadro de leitura e so deslocado no quadro seguinte).
//
// Banco de registradores (BG §6): enderecos nao mapeados e registradores
// somente leitura ignoram escritas [Duvida 17]; enderecos nao mapeados sao
// lidos como 0. START (AES_CONTROL[0]) e write-one-pulse: gera o_start por um
// ciclo de clk e e lido como 0.

module minisoc_spi #(
    parameter logic [31:0] VERSION_VALUE = 32'h0001_0000   // v1.0.0 [Duvida 18]
) (
    // Dominio always-on
    input  logic         clk,
    input  logic         rst_n,

    // Interface SPI (BG §3)
    input  logic         spi_sclk,
    input  logic         spi_cs_n,
    input  logic         spi_mosi,
    output logic         spi_miso,

    // Configuracao do AES engine
    output logic [127:0] o_key,           // KEY0..KEY3  (KEY0 = [127:96])
    output logic [127:0] o_iv,            // IV0..IV3    (IV0  = [127:96])
    output logic [63:0]  o_counter,       // COUNTER_HI = [63:32], COUNTER_LO = [31:0]
    output logic [31:0]  o_num_blocks,    // validado pelo AES engine (1..256)
    output logic [2:0]   o_mode,
    output logic         o_decrypt,
    output logic         o_start,         // pulso de um ciclo de clk

    // Status do AES engine (ja sincronizados para o dominio clk)
    input  logic         i_busy,
    input  logic         i_done,
    input  logic         i_error,
    input  logic [8:0]   i_blocks_done,

    // Controle do sistema
    output logic         o_mem_sel_aes,
    output logic         o_pll_enable,
    output logic [1:0]   o_pll_div_sel,
    input  logic         i_pll_locked
);

    // ---------------- Mapa de registradores (BG §6) ----------------

    localparam logic [5:0] ADDR_KEY0        = 6'h00;
    localparam logic [5:0] ADDR_KEY1        = 6'h01;
    localparam logic [5:0] ADDR_KEY2        = 6'h02;
    localparam logic [5:0] ADDR_KEY3        = 6'h03;
    localparam logic [5:0] ADDR_IV0         = 6'h04;
    localparam logic [5:0] ADDR_IV1         = 6'h05;
    localparam logic [5:0] ADDR_IV2         = 6'h06;
    localparam logic [5:0] ADDR_IV3         = 6'h07;
    localparam logic [5:0] ADDR_COUNTER_HI  = 6'h08;
    localparam logic [5:0] ADDR_COUNTER_LO  = 6'h09;
    localparam logic [5:0] ADDR_NUM_BLOCKS  = 6'h0A;
    localparam logic [5:0] ADDR_AES_CONTROL = 6'h0B;
    localparam logic [5:0] ADDR_AES_STATUS  = 6'h0C;
    localparam logic [5:0] ADDR_VERSION     = 6'h0D;
    localparam logic [5:0] ADDR_SYS_CONTROL = 6'h0E;
    localparam logic [5:0] ADDR_SYS_STATUS  = 6'h0F;

    localparam int FRAME_BITS = 40;

    // =====================================================================
    // Dominio spi_sclk
    // =====================================================================

    logic [38:0] shift_q;         // bits ja recebidos do quadro corrente
    logic [5:0]  rx_cnt_q;        // bordas de subida no quadro corrente
    logic [39:0] frame_q;         // ultimo quadro completo
    logic        frame_tgl_q;     // inverte a cada quadro completo
    logic [5:0]  tx_cnt_q;        // bordas de descida no quadro corrente

    // Contador de bits recebidos: reiniciado com spi_cs_n = 1
    always_ff @(posedge spi_sclk or posedge spi_cs_n) begin
        if (spi_cs_n) begin
            rx_cnt_q <= 6'd0;
        end else if (rx_cnt_q != FRAME_BITS[5:0]) begin
            rx_cnt_q <= rx_cnt_q + 6'd1;
        end
    end

    // Deslocamento e captura do quadro completo
    always_ff @(posedge spi_sclk or negedge rst_n) begin
        if (!rst_n) begin
            shift_q     <= '0;
            frame_q     <= '0;
            frame_tgl_q <= 1'b0;
        end else begin
            // spi_cs_n e usado apenas como reset dos contadores (regra STARC
            // 05-1.3.1.3): fora de uma transacao, rx_cnt_q fica em 0 e nenhum
            // quadro pode ser capturado.
            shift_q <= {shift_q[37:0], spi_mosi};
            if (rx_cnt_q == FRAME_BITS[5:0] - 6'd1) begin
                frame_q     <= {shift_q, spi_mosi};
                frame_tgl_q <= ~frame_tgl_q;
            end
        end
    end

    // Transmissao: o bit (39 - tx_cnt_q) do quadro de resposta fica no MISO.
    // tx_cnt_q avanca na borda de descida, de modo que o bit 39 esta valido
    // desde a descida de spi_cs_n e cada bit muda na descida de spi_sclk.
    always_ff @(negedge spi_sclk or posedge spi_cs_n) begin
        if (spi_cs_n) begin
            tx_cnt_q <= 6'd0;
        end else if (tx_cnt_q != FRAME_BITS[5:0] - 6'd1) begin
            tx_cnt_q <= tx_cnt_q + 6'd1;
        end
    end

    logic [39:0] tx_frame;
    logic [31:0] rd_data_q;       // dominio clk, quase-estatico

    // Com spi_cs_n = 1, tx_cnt_q fica em 0 e o MISO mostra o bit 39, que e
    // sempre 0; assim spi_cs_n nao precisa ser usado como dado.
    assign tx_frame = {8'h00, rd_data_q};
    assign spi_miso = tx_frame[6'd39 - tx_cnt_q];

    // =====================================================================
    // Travessia spi_sclk -> clk: sincronizacao por toggle (BG §5.3)
    // =====================================================================

    logic [2:0] tgl_sync_q;
    logic       frame_evt;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tgl_sync_q <= 3'b000;
        end else begin
            tgl_sync_q <= {tgl_sync_q[1:0], frame_tgl_q};
        end
    end

    // Pulso de um ciclo de clk por quadro recebido
    assign frame_evt = tgl_sync_q[2] ^ tgl_sync_q[1];

    logic        frm_rd;
    logic [5:0]  frm_addr;
    logic [31:0] frm_data;

    assign frm_rd   = frame_q[39];
    assign frm_addr = frame_q[38:33];
    assign frm_data = frame_q[31:0];

    // =====================================================================
    // Dominio clk: banco de registradores
    // =====================================================================

    logic [31:0] key_q [0:3];
    logic [31:0] iv_q  [0:3];
    logic [31:0] counter_hi_q, counter_lo_q;
    logic [31:0] num_blocks_q;
    logic [2:0]  mode_q;
    logic        decrypt_q;
    logic        start_q;
    logic        mem_sel_aes_q;
    logic        pll_enable_q;
    logic [1:0]  pll_div_sel_q;

    logic        wr_en;
    logic        rd_en;

    assign wr_en = frame_evt && !frm_rd;
    assign rd_en = frame_evt &&  frm_rd;

    // Escrita
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int i = 0; i < 4; i++) begin
                key_q[i] <= '0;
                iv_q[i]  <= '0;
            end
            counter_hi_q  <= '0;
            counter_lo_q  <= '0;
            num_blocks_q  <= '0;
            mode_q        <= 3'b000;
            decrypt_q     <= 1'b0;
            start_q       <= 1'b0;
            mem_sel_aes_q <= 1'b0;
            pll_enable_q  <= 1'b0;
            pll_div_sel_q <= 2'b00;
        end else begin
            start_q <= 1'b0;
            if (wr_en) begin
                case (frm_addr)
                    ADDR_KEY0:        key_q[0]     <= frm_data;
                    ADDR_KEY1:        key_q[1]     <= frm_data;
                    ADDR_KEY2:        key_q[2]     <= frm_data;
                    ADDR_KEY3:        key_q[3]     <= frm_data;
                    ADDR_IV0:         iv_q[0]      <= frm_data;
                    ADDR_IV1:         iv_q[1]      <= frm_data;
                    ADDR_IV2:         iv_q[2]      <= frm_data;
                    ADDR_IV3:         iv_q[3]      <= frm_data;
                    ADDR_COUNTER_HI:  counter_hi_q <= frm_data;
                    ADDR_COUNTER_LO:  counter_lo_q <= frm_data;
                    ADDR_NUM_BLOCKS:  num_blocks_q <= frm_data;
                    ADDR_AES_CONTROL: begin
                        start_q   <= frm_data[0];
                        decrypt_q <= frm_data[1];
                        mode_q    <= frm_data[4:2];
                    end
                    ADDR_SYS_CONTROL: begin
                        mem_sel_aes_q <= frm_data[0];
                        pll_enable_q  <= frm_data[1];
                        pll_div_sel_q <= frm_data[3:2];
                    end
                    default: ;    // somente leitura ou nao mapeado: ignorado
                endcase
            end
        end
    end

    // Leitura: valor capturado no quadro de leitura e enviado no seguinte
    logic [31:0] rd_mux;

    always_comb begin
        case (frm_addr)
            ADDR_KEY0:        rd_mux = key_q[0];
            ADDR_KEY1:        rd_mux = key_q[1];
            ADDR_KEY2:        rd_mux = key_q[2];
            ADDR_KEY3:        rd_mux = key_q[3];
            ADDR_IV0:         rd_mux = iv_q[0];
            ADDR_IV1:         rd_mux = iv_q[1];
            ADDR_IV2:         rd_mux = iv_q[2];
            ADDR_IV3:         rd_mux = iv_q[3];
            ADDR_COUNTER_HI:  rd_mux = counter_hi_q;
            ADDR_COUNTER_LO:  rd_mux = counter_lo_q;
            ADDR_NUM_BLOCKS:  rd_mux = num_blocks_q;
            ADDR_AES_CONTROL: rd_mux = {27'd0, mode_q, decrypt_q, 1'b0};
            ADDR_AES_STATUS:  rd_mux = {20'd0, i_blocks_done, i_error, i_done, i_busy};
            ADDR_VERSION:     rd_mux = VERSION_VALUE;
            ADDR_SYS_CONTROL: rd_mux = {28'd0, pll_div_sel_q, pll_enable_q, mem_sel_aes_q};
            ADDR_SYS_STATUS:  rd_mux = {31'd0, i_pll_locked};
            default:          rd_mux = 32'd0;
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_data_q <= '0;
        end else if (rd_en) begin
            rd_data_q <= rd_mux;
        end
    end

    // ---------------- Saidas ----------------

    assign o_key         = {key_q[0], key_q[1], key_q[2], key_q[3]};
    assign o_iv          = {iv_q[0],  iv_q[1],  iv_q[2],  iv_q[3]};
    assign o_counter     = {counter_hi_q, counter_lo_q};
    assign o_num_blocks  = num_blocks_q;
    assign o_mode        = mode_q;
    assign o_decrypt     = decrypt_q;
    assign o_start       = start_q;
    assign o_mem_sel_aes = mem_sel_aes_q;
    assign o_pll_enable  = pll_enable_q;
    assign o_pll_div_sel = pll_div_sel_q;

endmodule
