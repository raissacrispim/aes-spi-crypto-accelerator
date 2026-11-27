`timescale 1ns/1ps

// AES engine do MiniSoC (Block Guide §8): controle, modos de operacao e acesso
// a memoria compartilhada. Todo o modulo esta no dominio sys_clk.
//
// Microarquitetura (docs/architecture/microarquitetura_v1.0.md, secoes 3.3 e 3.4):
//   - no START (pulso de um ciclo, ignorado com BUSY = 1) a configuracao e
//     capturada: KEY, IV, COUNTER, MODE, DECRYPT e NUM_BLOCKS (BG §8.3);
//   - configuracao valida: NUM_BLOCKS em 1..256 e MODE implementado; caso
//     contrario ERROR = 1 e DONE = 1, sem acesso a memoria [Duvida 11];
//   - para cada bloco i (enderecos 4i..4i+3, Word 0 = bits [127:96]):
//     le 4 palavras, aplica o encadeamento de entrada, roda o datapath,
//     aplica o encadeamento de saida e escreve o resultado no mesmo endereco;
//   - DONE fica em 1 ate o proximo START aceito; BLOCKS_DONE conta os blocos
//     ja escritos.
//
// Modos implementados na v1.0 (MODE): 000 ECB, 001 CBC, 101 CTR. PCBC (010),
// CFB (011) e OFB (100) entram na v1.1 (Semana 10) e, ate la, sao tratados
// como configuracao invalida. MODE 110 e 111 sao sempre invalidos.
//
//   ECB: Y = E(X) / D(X)
//   CBC: cifra Y = E(X ^ chain), chain <- Y ; decifra Y = D(X) ^ chain, chain <- X
//   CTR: Y = X ^ E(IV ^ {64'b0, ctr}), ctr <- ctr + 1 (DECRYPT ignorado)

module minisoc_aes_top (
    input  logic         clk,             // sys_clk
    input  logic         rst_n,

    // Configuracao (estavel durante a operacao, capturada no START)
    input  logic         i_start,
    input  logic [127:0] i_key,
    input  logic [127:0] i_iv,
    input  logic [63:0]  i_counter,
    input  logic [31:0]  i_num_blocks,
    input  logic [2:0]   i_mode,
    input  logic         i_decrypt,

    // Porta da memoria compartilhada (leitura com 1 ciclo de latencia)
    output logic [9:0]   o_mem_addr,
    output logic [31:0]  o_mem_wdata,
    output logic         o_mem_we,
    input  logic [31:0]  i_mem_rdata,

    // Status
    output logic         o_busy,
    output logic         o_done,
    output logic         o_error,
    output logic [8:0]   o_blocks_done
);

    localparam logic [2:0] MODE_ECB = 3'b000;
    localparam logic [2:0] MODE_CBC = 3'b001;
    localparam logic [2:0] MODE_CTR = 3'b101;

    typedef enum logic [3:0] {
        S_IDLE,
        S_CHECK,
        S_KEY_EXP,
        S_READ,
        S_RUN_START,
        S_RUN_WAIT,
        S_WRITE,
        S_NEXT,
        S_FINISH
    } state_t;

    // ---------------- Registradores ----------------

    state_t       state_q;
    logic [127:0] key_q;
    logic [127:0] iv_q;
    logic [63:0]  ctr_q;
    logic [2:0]   mode_q;
    logic         decrypt_q;
    logic [8:0]   nblk_q;             // 1..256
    logic         cfg_ok_q;
    logic [127:0] chain_q;
    logic [127:0] x_q;                // bloco lido da memoria
    logic [127:0] y_q;                // bloco a escrever
    logic [8:0]   blk_q;              // bloco corrente
    logic [2:0]   cnt_q;              // palavra corrente em READ/WRITE
    logic         busy_q;
    logic         done_q;
    logic         error_q;
    logic [8:0]   blocks_done_q;

    // ---------------- Expansao de chave e datapath ----------------

    logic         ke_start;
    logic         ke_done;
    logic         ke_busy;
    logic         ke_ready;
    logic [3:0]   rk_idx;
    logic [127:0] rk;

    logic         dp_start;
    logic         dp_decrypt;
    logic [127:0] dp_in;
    logic         dp_busy;
    logic         dp_done;
    logic [127:0] dp_out;

    minisoc_aes_key_exp u_key_exp (
        .clk      (clk),
        .rst_n    (rst_n),
        .i_start  (ke_start),
        .i_key    (key_q),
        .o_busy   (ke_busy),
        .o_ready  (ke_ready),
        .o_done   (ke_done),
        .i_rk_idx (rk_idx),
        .o_rk     (rk)
    );

    minisoc_aes_dp u_dp (
        .clk       (clk),
        .rst_n     (rst_n),
        .i_start   (dp_start),
        .i_decrypt (dp_decrypt),
        .i_block   (dp_in),
        .o_busy    (dp_busy),
        .o_done    (dp_done),
        .o_block   (dp_out),
        .o_rk_idx  (rk_idx),
        .i_rk      (rk)
    );

    // ---------------- Validacao da configuracao ----------------

    logic num_ok;
    logic mode_ok;

    assign num_ok  = (i_num_blocks != 32'd0) && (i_num_blocks <= 32'd256);
    assign mode_ok = (i_mode == MODE_ECB) || (i_mode == MODE_CBC) || (i_mode == MODE_CTR);

    // ---------------- Encadeamento (secao 3.3) ----------------

    logic [127:0] ctr_block;          // IV ^ {64'b0, ctr}
    logic [127:0] y_next;             // saida do bloco apos o datapath

    assign ctr_block  = iv_q ^ {64'h0, ctr_q};
    assign dp_decrypt = decrypt_q && (mode_q != MODE_CTR);

    always_comb begin
        case (mode_q)
            MODE_CBC: dp_in = decrypt_q ? x_q : (x_q ^ chain_q);
            MODE_CTR: dp_in = ctr_block;
            default:  dp_in = x_q;
        endcase
    end

    always_comb begin
        case (mode_q)
            MODE_CBC: y_next = decrypt_q ? (dp_out ^ chain_q) : dp_out;
            MODE_CTR: y_next = x_q ^ dp_out;
            default:  y_next = dp_out;
        endcase
    end

    // ---------------- Porta da memoria ----------------

    assign o_mem_addr  = {blk_q[7:0], cnt_q[1:0]};
    assign o_mem_we    = (state_q == S_WRITE);

    always_comb begin
        case (cnt_q[1:0])
            2'd0:    o_mem_wdata = y_q[127:96];
            2'd1:    o_mem_wdata = y_q[95:64];
            2'd2:    o_mem_wdata = y_q[63:32];
            default: o_mem_wdata = y_q[31:0];
        endcase
    end

    // ---------------- Proximo estado (combinacional) ----------------

    state_t       state_d;
    logic [127:0] key_d;
    logic [127:0] iv_d;
    logic [63:0]  ctr_d;
    logic [2:0]   mode_d;
    logic         decrypt_d;
    logic [8:0]   nblk_d;
    logic         cfg_ok_d;
    logic [127:0] chain_d;
    logic [127:0] x_d;
    logic [127:0] y_d;
    logic [8:0]   blk_d;
    logic [2:0]   cnt_d;
    logic         busy_d;
    logic         done_d;
    logic         error_d;
    logic [8:0]   blocks_done_d;

    always_comb begin
        state_d       = state_q;
        key_d         = key_q;
        iv_d          = iv_q;
        ctr_d         = ctr_q;
        mode_d        = mode_q;
        decrypt_d     = decrypt_q;
        nblk_d        = nblk_q;
        cfg_ok_d      = cfg_ok_q;
        chain_d       = chain_q;
        x_d           = x_q;
        y_d           = y_q;
        blk_d         = blk_q;
        cnt_d         = cnt_q;
        busy_d        = busy_q;
        done_d        = done_q;
        error_d       = error_q;
        blocks_done_d = blocks_done_q;
        ke_start      = 1'b0;
        dp_start      = 1'b0;

        case (state_q)
            S_IDLE: begin
                if (i_start) begin
                    // Captura da configuracao (BG §8.3)
                    key_d         = i_key;
                    iv_d          = i_iv;
                    ctr_d         = i_counter;
                    mode_d        = i_mode;
                    decrypt_d     = i_decrypt;
                    nblk_d        = i_num_blocks[8:0];
                    cfg_ok_d      = num_ok && mode_ok;
                    chain_d       = i_iv;
                    blk_d         = 9'd0;
                    cnt_d         = 3'd0;
                    busy_d        = 1'b1;
                    done_d        = 1'b0;
                    error_d       = 1'b0;
                    blocks_done_d = 9'd0;
                    state_d       = S_CHECK;
                end
            end

            S_CHECK: begin
                if (!cfg_ok_q) begin
                    error_d = 1'b1;
                    state_d = S_FINISH;
                end else if (!ke_busy) begin
                    // Dispara a expansao de chave (com o key_exp livre)
                    ke_start = 1'b1;
                    state_d  = S_KEY_EXP;
                end
            end

            S_KEY_EXP: begin
                if (ke_done) begin
                    cnt_d   = 3'd0;
                    state_d = S_READ;
                end
            end

            S_READ: begin
                // Endereco da palavra cnt_q no ciclo cnt_q (0..3); o dado
                // chega no ciclo seguinte (memoria sincrona)
                case (cnt_q)
                    3'd1:    x_d[127:96] = i_mem_rdata;
                    3'd2:    x_d[95:64]  = i_mem_rdata;
                    3'd3:    x_d[63:32]  = i_mem_rdata;
                    3'd4:    x_d[31:0]   = i_mem_rdata;
                    default: ;
                endcase
                if (cnt_q == 3'd4) begin
                    cnt_d   = 3'd0;
                    state_d = S_RUN_START;
                end else begin
                    cnt_d = cnt_q + 3'd1;
                end
            end

            S_RUN_START: begin
                // Dispara o datapath com as round keys prontas e o datapath livre
                if (ke_ready && !dp_busy) begin
                    dp_start = 1'b1;
                    state_d  = S_RUN_WAIT;
                end
            end

            S_RUN_WAIT: begin
                if (dp_done) begin
                    y_d = y_next;
                    case (mode_q)
                        MODE_CBC: chain_d = decrypt_q ? x_q : dp_out;
                        MODE_CTR: ctr_d   = ctr_q + 64'd1;
                        default:  ;
                    endcase
                    cnt_d   = 3'd0;
                    state_d = S_WRITE;
                end
            end

            S_WRITE: begin
                if (cnt_q == 3'd3) begin
                    cnt_d   = 3'd0;
                    state_d = S_NEXT;
                end else begin
                    cnt_d = cnt_q + 3'd1;
                end
            end

            S_NEXT: begin
                blk_d         = blk_q + 9'd1;
                blocks_done_d = blocks_done_q + 9'd1;
                if ((blk_q + 9'd1) == nblk_q) begin
                    state_d = S_FINISH;
                end else begin
                    state_d = S_READ;
                end
            end

            S_FINISH: begin
                busy_d  = 1'b0;
                done_d  = 1'b1;
                state_d = S_IDLE;
            end

            default: begin
                state_d = S_IDLE;
            end
        endcase
    end

    // ---------------- Registradores ----------------

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state_q       <= S_IDLE;
            key_q         <= '0;
            iv_q          <= '0;
            ctr_q         <= '0;
            mode_q        <= 3'b000;
            decrypt_q     <= 1'b0;
            nblk_q        <= 9'd0;
            cfg_ok_q      <= 1'b0;
            chain_q       <= '0;
            x_q           <= '0;
            y_q           <= '0;
            blk_q         <= 9'd0;
            cnt_q         <= 3'd0;
            busy_q        <= 1'b0;
            done_q        <= 1'b0;
            error_q       <= 1'b0;
            blocks_done_q <= 9'd0;
        end else begin
            state_q       <= state_d;
            key_q         <= key_d;
            iv_q          <= iv_d;
            ctr_q         <= ctr_d;
            mode_q        <= mode_d;
            decrypt_q     <= decrypt_d;
            nblk_q        <= nblk_d;
            cfg_ok_q      <= cfg_ok_d;
            chain_q       <= chain_d;
            x_q           <= x_d;
            y_q           <= y_d;
            blk_q         <= blk_d;
            cnt_q         <= cnt_d;
            busy_q        <= busy_d;
            done_q        <= done_d;
            error_q       <= error_d;
            blocks_done_q <= blocks_done_d;
        end
    end

    assign o_busy        = busy_q;
    assign o_done        = done_q;
    assign o_error       = error_q;
    assign o_blocks_done = blocks_done_q;

endmodule
