# Fluxo: lint (SpyGlass) + compilacao e simulacao (VCS) de todos os testbenches
#
# Uso:
#   make test                      lint de todos os modulos + todos os testbenches
#   make lint                      somente lint
#   make sim                       somente simulacao
#   make lint-<modulo>             lint de um modulo (ex.: make lint-minisoc_aes_sub_bytes)
#   make sim-<testbench>           um testbench (ex.: make sim-minisoc_aes_sbox_tb)
#   make cdc                       analise de CDC do minisoc_top (SpyGlass), nos dois modos da memoria
#   make syn                       sintese inicial do minisoc_top (Design Compiler), sys_clk a 2000, 500 e 250 MHz
#   make syn-<MHz>                 uma so frequencia: syn-2000, syn-500 ou syn-250
#   make clean                     remove os arquivos gerados
#
# Antes, carregar o ambiente Synopsys: source /Tools/synopsys-scripts/snps.sh

SHELL       := /bin/bash
.SHELLFLAGS := -o pipefail -c

VCS      = vcs
DC       = dc_shell
SPYGLASS = spyglass

RTL_F    = scripts/rtl.f
BUILD    = build
LOG_DIR  = docs/reports/logs

# Testbenches: tb/<nome>.sv, com modulo de topo de mesmo nome
TESTS = minisoc_aes_sbox_tb \
        minisoc_aes_sub_shift_tb \
        minisoc_aes_round_tb \
        minisoc_aes_dp_tb \
        minisoc_spi_tb \
        minisoc_aes_top_tb \
        minisoc_top_tb

# Modulos analisados pelo lint (cada um como topo)
LINT_TOPS = minisoc_aes_sub_bytes \
            minisoc_aes_inv_sub_bytes \
            minisoc_aes_shift_rows \
            minisoc_aes_inv_shift_rows \
            minisoc_aes_mix_columns \
            minisoc_aes_inv_mix_columns \
            minisoc_aes_add_round_key \
            minisoc_aes_key_exp \
            minisoc_aes_dp \
            minisoc_spi \
            minisoc_pll_mock \
            minisoc_memory \
            minisoc_aes_top \
            minisoc_top

LINT_TARGETS = $(addprefix lint-,$(LINT_TOPS))
SIM_TARGETS  = $(addprefix sim-,$(TESTS))

.PHONY: all check-env lint sim cdc syn test clean $(SYN_TARGETS) $(CDC_TARGETS) $(LINT_TARGETS) $(SIM_TARGETS)

all: test

check-env:
	@for t in $(VCS) $(SPYGLASS); do \
		command -v $$t >/dev/null || { \
			echo "ERRO: '$$t' nao encontrado. Execute: source /Tools/synopsys-scripts/snps.sh"; \
			exit 1; }; \
	done

lint: $(LINT_TARGETS)

$(LINT_TARGETS): lint-%: check-env
	@echo "=== SpyGlass Lint: $* ==="
	@mkdir -p $(BUILD)/lint $(LOG_DIR)
	@printf 'read_file -type sourcelist $(RTL_F)\nset_option enableSV yes\nset_option top $*\nset_option mthresh 65536\n' > $(BUILD)/lint/$*.prj
	$(SPYGLASS) -batch -project $(BUILD)/lint/$*.prj -goals "lint/lint_rtl" | tee $(LOG_DIR)/lint_$*.log

sim: $(SIM_TARGETS)

$(SIM_TARGETS): sim-%: check-env
	@echo "=== VCS: $* ==="
	@mkdir -p $(BUILD)/$* $(LOG_DIR)
	$(VCS) -full64 -sverilog -f $(RTL_F) tb/$*.sv -top $* \
		-o $(BUILD)/$*/simv -Mdir=$(BUILD)/$*/csrc | tee $(LOG_DIR)/compile_$*.log
	$(BUILD)/$*/simv -no_save | tee $(LOG_DIR)/sim_$*.log

# Analise de CDC do topo: restricoes em scripts/cdc/; roda nos dois modos da
# memoria (MEM_SEL_AES = 1, aes; MEM_SEL_AES = 0, ext)
CDC_MODES = aes ext

CDC_TARGETS = $(addprefix cdc-,$(CDC_MODES))

cdc: $(CDC_TARGETS)

$(CDC_TARGETS): cdc-%: check-env
	@echo "=== SpyGlass CDC: minisoc_top, memoria em modo $* ==="
	@mkdir -p $(BUILD)/cdc_$* $(LOG_DIR)
	@printf 'read_file -type sourcelist $(RTL_F)\nset_option enableSV yes\nset_option top minisoc_top\nset_option mthresh 65536\nread_file -type sgdc scripts/cdc/minisoc_top.sgdc\nread_file -type sgdc scripts/cdc/mem_sel_$*.sgdc\n' > $(BUILD)/cdc_$*/minisoc_top.prj
	$(SPYGLASS) -batch -project $(BUILD)/cdc_$*/minisoc_top.prj -goals "cdc/cdc_setup_check,cdc/cdc_verify_struct" | tee $(LOG_DIR)/cdc_minisoc_top_$*.log

# Sintese inicial do topo: uma execucao por frequencia de sys_clk (divisores
# /1, /4 e /8 do PLL); relatorios em syn/reports/sys_<MHz>mhz/, netlist em
# build/syn/sys_<MHz>mhz/
SYN_FREQS   = 2000 500 250
SYN_TARGETS = $(addprefix syn-,$(SYN_FREQS))

syn: $(SYN_TARGETS)

$(SYN_TARGETS): syn-%:
	@command -v $(DC) >/dev/null || { echo "ERRO: '$(DC)' nao encontrado. Execute: source /Tools/synopsys-scripts/snps.sh"; exit 1; }
	@echo "=== Design Compiler: minisoc_top, sys_clk a $* MHz ==="
	@mkdir -p $(BUILD)/syn/sys_$*mhz syn/reports/sys_$*mhz
	SYS_MHZ=$* $(DC) -64bit -f syn/scripts/dc.tcl | tee syn/reports/sys_$*mhz/dc.log

test: lint sim
	@echo "=== Fluxo concluido com sucesso ==="

clean:
	@echo "=== Cleaning generated files ==="
	rm -rf $(BUILD) csrc simv simv.daidir ucli.key
	rm -rf scripts/lint
	rm -f spyglass.out
