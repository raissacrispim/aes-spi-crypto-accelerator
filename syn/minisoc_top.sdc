# Restricoes de timing do MiniSoC AES (Semana 8, sintese inicial).
#
# Clocks do Block Guide (§3 e §4):
#   clk      2 GHz   (referencia always-on)
#   sys_clk  ate 2 GHz (saida do PLL mock; pior caso /1)
#   spi_sclk ate 25 MHz
#   mem_clk  ate 200 MHz
# Os quatro clocks sao assincronos entre si (microarquitetura, secao 5.1); as
# travessias sao feitas por sincronizadores, verificados na analise de CDC.

# Frequencia alvo do sys_clk em MHz (variavel de ambiente SYS_MHZ, definida
# pelo Makefile): 2000 (/1, pior caso do Block Guide), 500 (/4) ou 250 (/8).
set SYS_MHZ    [expr {[info exists ::env(SYS_MHZ)] ? $::env(SYS_MHZ) : 2000}]
set SYS_PERIOD [expr {1000.0 / $SYS_MHZ}]

create_clock -name clk      -period 0.5  [get_ports clk]
create_clock -name spi_sclk -period 40.0 [get_ports spi_sclk]
create_clock -name mem_clk  -period 5.0  [get_ports mem_clk]

# sys_clk nasce na saida do PLL mock (caixa-preta na sintese)
create_clock -name sys_clk  -period $SYS_PERIOD [get_pins u_pll/o_sys_clk]

set_clock_groups -asynchronous \
    -group {clk} -group {sys_clk} -group {spi_sclk} -group {mem_clk}

# Incerteza de setup (jitter + skew estimado antes do CTS): 5 % do periodo.
# Para hold vale so o skew estimado (o jitter de ciclo nao afeta hold, que e
# checado na mesma borda); usar os 5 % tambem em hold criava violacoes
# artificiais de ate 2 ns no spi_sclk. Hold e corrigido apos o CTS.
set_clock_uncertainty -setup 0.025 [get_clocks clk]
set_clock_uncertainty -setup [expr {0.05 * $SYS_PERIOD}] [get_clocks sys_clk]
set_clock_uncertainty -setup 2.0   [get_clocks spi_sclk]
set_clock_uncertainty -setup 0.25  [get_clocks mem_clk]
set_clock_uncertainty -hold  0.02  [get_clocks {clk sys_clk spi_sclk mem_clk}]

# Transicao estimada nos pinos de clock antes do CTS. Sem isso, o sys_clk
# (gerado por uma caixa-preta, sem celula de acionamento) herdava a transicao
# calculada pelo modelo de carga de fio sobre 2452 destinos, o que inflava a
# potencia interna dos flip-flops em ~100 vezes.
set_clock_transition 0.05 [all_clocks]

# Entradas e saidas: 30 % do periodo da interface consumido fora do chip
set_input_delay  12.0 -clock spi_sclk [get_ports {spi_mosi spi_cs_n}]
set_output_delay 12.0 -clock spi_sclk -clock_fall [get_ports spi_miso]
set_input_delay  1.5  -clock mem_clk  [get_ports {mem_i_data* mem_i_wr_en mem_i_addr*}]
set_output_delay 1.5  -clock mem_clk  [get_ports mem_o_data*]

# rst_n e assincrono (sincronizado internamente)
set_false_path -from [get_ports rst_n]

# Ambiente: celula de acionamento e carga tipicas da biblioteca
set_driving_cell -lib_cell INVX1_RVT [remove_from_collection [all_inputs] \
    [get_ports {clk spi_sclk mem_clk}]]
set_load 0.005 [all_outputs]
