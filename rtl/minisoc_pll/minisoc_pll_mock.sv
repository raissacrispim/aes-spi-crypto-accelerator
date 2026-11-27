`timescale 1ns/1ps

// Modelo RTL do PLL (Block Guide §4.1). E um modelo de integracao, nao uma
// macro PLL de implementacao fisica (LIM-PLL-01); na sintese e tratado como
// caixa-preta.
//
// Comportamento:
//   - Referencia clk de 2 GHz; divisor selecionado por i_div_sel:
//       00 -> /1 (2 GHz), 01 -> /2 (1 GHz), 10 -> /4 (500 MHz), 11 -> /8 (250 MHz).
//   - Com i_enable = 0: o_locked = 0 e o_sys_clk fica parado em 0.
//   - Apos i_enable = 1: aguarda um numero pseudoaleatorio de ciclos de clk,
//     entre LOCK_MIN e LOCK_MIN + 63 [Duvida 15], e entao eleva o_locked e
//     libera o clock selecionado.
//   - i_div_sel e capturado enquanto o PLL esta desabilitado; mudancas com o
//     PLL habilitado so valem apos desabilitar e habilitar de novo.
//
// Liberacao do clock sem glitch: o enable da saida (gate_en_q) so muda na
// borda de descida de clk e apenas quando o clock dividido selecionado esta
// em 0, de modo que o AND com o clock nunca gera pulso parcial.

module minisoc_pll_mock #(
    parameter int LOCK_MIN = 16
) (
    input  logic       clk,          // referencia de 2 GHz
    input  logic       rst_n,
    input  logic       i_enable,
    input  logic [1:0] i_div_sel,
    output logic       o_sys_clk,
    output logic       o_locked
);

    // ---------------- Divisor ----------------

    logic [2:0] div_cnt_q;
    logic [1:0] div_sel_q;
    logic       div_clk;          // clock dividido selecionado (sem gate)
    logic       div_clk_low;      // div_clk em 0 na borda de descida de clk

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            div_cnt_q <= 3'd0;
        end else begin
            div_cnt_q <= div_cnt_q + 3'd1;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            div_sel_q <= 2'b00;
        end else if (!i_enable) begin
            div_sel_q <= i_div_sel;
        end
    end

    always_comb begin
        case (div_sel_q)
            2'b00:   begin div_clk = clk;          div_clk_low = 1'b1;          end
            2'b01:   begin div_clk = div_cnt_q[0]; div_clk_low = !div_cnt_q[0]; end
            2'b10:   begin div_clk = div_cnt_q[1]; div_clk_low = !div_cnt_q[1]; end
            default: begin div_clk = div_cnt_q[2]; div_clk_low = !div_cnt_q[2]; end
        endcase
    end

    // ---------------- Lock pseudoaleatorio ----------------

    // LFSR de 8 bits (x^8 + x^6 + x^5 + x^4 + 1), livre desde o reset
    logic [7:0] lfsr_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lfsr_q <= 8'hA5;
        end else begin
            lfsr_q <= {lfsr_q[6:0], lfsr_q[7] ^ lfsr_q[5] ^ lfsr_q[4] ^ lfsr_q[3]};
        end
    end

    logic       enable_q;
    logic [6:0] lock_cnt_q;
    logic       locked_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            enable_q   <= 1'b0;
            lock_cnt_q <= 7'd0;
            locked_q   <= 1'b0;
        end else begin
            enable_q <= i_enable;
            if (!i_enable) begin
                lock_cnt_q <= 7'd0;
                locked_q   <= 1'b0;
            end else if (!enable_q) begin
                // Borda de subida do enable: sorteia o tempo de aquisicao
                lock_cnt_q <= LOCK_MIN[6:0] + {1'b0, lfsr_q[5:0]};
            end else if (lock_cnt_q != 7'd0) begin
                lock_cnt_q <= lock_cnt_q - 7'd1;
                if (lock_cnt_q == 7'd1) begin
                    locked_q <= 1'b1;
                end
            end
        end
    end

    // ---------------- Liberacao do clock sem glitch ----------------

    logic gate_en_q;

    always_ff @(negedge clk or negedge rst_n) begin
        if (!rst_n) begin
            gate_en_q <= 1'b0;
        end else if (div_clk_low) begin
            gate_en_q <= locked_q;
        end
    end

    assign o_sys_clk = div_clk & gate_en_q;
    assign o_locked  = locked_q;

endmodule
