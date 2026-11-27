`timescale 1ns/1ps

// Memoria compartilhada do MiniSoC (Block Guide §7).
//
// Microarquitetura (docs/architecture/microarquitetura_v1.0.md, secao 7):
//   - 1024 palavras de 32 bits, porta unica, sincrona e sem reset;
//   - escrita na borda de subida com wr_en = 1; leitura registrada, com o dado
//     disponivel no ciclo seguinte (leitura antes da escrita) [Duvida 2];
//   - ownership por i_mem_sel_aes:
//       0 -> interface MEMORY DATA (mem_clk, mem_i_addr, mem_i_data, mem_i_wr_en)
//       1 -> AES engine          (sys_clk, i_aes_addr, i_aes_wdata, i_aes_we)
//     o mux seleciona endereco, dado, write-enable e clock de um unico lado, de
//     modo que nao ha travessia de dados entre mem_clk e sys_clk. A troca de
//     ownership so deve ocorrer com os dois lados ociosos [Duvida 4];
//   - o registrador de leitura e compartilhado: mem_o_data e o_aes_rdata
//     mostram o ultimo valor lido, qualquer que seja o dono [Duvida 3].

module minisoc_memory (
    input  logic        i_mem_sel_aes,  // 0 = interface externa, 1 = AES engine

    // Interface MEMORY DATA (externa)
    input  logic        mem_clk,
    input  logic [9:0]  mem_i_addr,
    input  logic [31:0] mem_i_data,
    input  logic        mem_i_wr_en,
    output logic [31:0] mem_o_data,

    // Porta do AES engine (dominio sys_clk)
    input  logic        sys_clk,
    input  logic [9:0]  i_aes_addr,
    input  logic [31:0] i_aes_wdata,
    input  logic        i_aes_we,
    output logic [31:0] o_aes_rdata
);

    logic        ram_clk;
    logic [9:0]  ram_addr;
    logic [31:0] ram_wdata;
    logic        ram_we;
    logic [31:0] rdata_q;

    logic [31:0] mem_q [0:1023];

    // Mux de ownership (clock, endereco, dado e write-enable)
    assign ram_clk   = i_mem_sel_aes ? sys_clk     : mem_clk;
    assign ram_addr  = i_mem_sel_aes ? i_aes_addr  : mem_i_addr;
    assign ram_wdata = i_mem_sel_aes ? i_aes_wdata : mem_i_data;
    assign ram_we    = i_mem_sel_aes ? i_aes_we    : mem_i_wr_en;

    always_ff @(posedge ram_clk) begin
        if (ram_we) begin
            mem_q[ram_addr] <= ram_wdata;
        end
        rdata_q <= mem_q[ram_addr];
    end

    assign mem_o_data  = rdata_q;
    assign o_aes_rdata = rdata_q;

endmodule
