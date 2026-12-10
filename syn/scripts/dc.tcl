# Sintese inicial do MiniSoC AES com o Design Compiler (Semana 8).
#
# Uso: make syn          (as tres frequencias de sys_clk: 2000, 500 e 250 MHz)
#      make syn-<MHz>    (uma frequencia: syn-2000, syn-500 ou syn-250)
#
# - Biblioteca: SAED32 RVT, corner tipico (tt, 1,05 V, 25 C).
# - PLL mock e memoria sao caixas-pretas (nao sao lidos): o PLL e um modelo
#   de integracao (LIM-PLL-01) e a memoria sera uma macro de SRAM.
# - Relatorios em syn/reports/sys_<MHz>mhz/; netlist, ddc e SVF em
#   build/syn/sys_<MHz>mhz/.

set PDK      /Tools/PDK/SAED32/EDK_Digital
set LIB_NAME saed32rvt_tt1p05v25c
set LIB_DB   ""
foreach cand [list \
        $PDK/lib/stdcell_rvt/db_nldm/$LIB_NAME.db \
        $PDK/references/chiptop/clock_gating/dc/models/$LIB_NAME.db] {
    if {[file exists $cand]} { set LIB_DB $cand; break }
}
if {$LIB_DB eq ""} {
    echo "ERRO: biblioteca $LIB_NAME.db nao encontrada em $PDK"
    exit 1
}
echo "Biblioteca: $LIB_DB"

set SYS_MHZ [expr {[info exists ::env(SYS_MHZ)] ? $::env(SYS_MHZ) : 2000}]
set RUN     sys_${SYS_MHZ}mhz
set OUT     build/syn/$RUN
set RPT     syn/reports/$RUN
file mkdir $OUT $OUT/WORK $RPT
echo "Execucao: $RUN (sys_clk = $SYS_MHZ MHz)"

# SVF para a verificacao formal (Formality, Semana 9)
set_svf $OUT/minisoc_top.svf

set_app_var search_path    [concat . [file dirname $LIB_DB] $search_path]
set_app_var target_library [list $LIB_DB]
set_app_var link_library   [concat * $target_library]
define_design_lib WORK -path $OUT/WORK

# RTL: tudo de scripts/rtl.f, exceto as caixas-pretas
set BLACKBOX_FILES {rtl/minisoc_pll/minisoc_pll_mock.sv rtl/minisoc_mem/minisoc_memory.sv}
set RTL_FILES {}
set fh [open scripts/rtl.f r]
foreach line [split [read $fh] "\n"] {
    set f [string trim $line]
    if {$f eq "" || [string match "#*" $f]} continue
    if {[lsearch -exact $BLACKBOX_FILES $f] >= 0} continue
    lappend RTL_FILES $f
}
close $fh

analyze -format sverilog $RTL_FILES
elaborate minisoc_top
current_design minisoc_top
link
uniquify

check_design > $RPT/check_design.rpt

source syn/minisoc_top.sdc
check_timing > $RPT/check_timing.rpt

# compile_ultra exige licenca DC Ultra; sem ela, compile com esforco alto
if {[catch {compile_ultra -no_autoungroup} err]} {
    echo "AVISO: compile_ultra indisponivel ($err); usando compile -map_effort high"
    compile -map_effort high
}

# Relatorios de baseline
report_qor                                   > $RPT/qor.rpt
report_area -hierarchy                       > $RPT/area.rpt
report_clock -attributes                     > $RPT/clocks.rpt
report_constraint -all_violators             > $RPT/constraint.rpt
report_reference -hierarchy                  > $RPT/reference.rpt
report_net_fanout -high_fanout               > $RPT/fanout.rpt
report_design                                > $RPT/design.rpt

# Timing: pior caminho de setup por grupo de clock, e hold
foreach g {clk sys_clk spi_sclk} {
    report_timing -group $g -max_paths 5 -nworst 1 -sort_by slack \
        -transition_time -nets -input_pins  > $RPT/timing_$g.rpt
}
report_timing -delay_type min -max_paths 10 > $RPT/timing_hold.rpt

# Potencia: atividade padrao do DC (sem SAIF): probabilidade estatica 0,5 e
# taxa de transicao 0,1 nas entradas e saidas de caixas-pretas.
# power_wlm.rpt: como o DC estima, com a capacitancia de fio das redes de
# clock extrapolada pelo modelo de carga de fio (~1 nF no sys_clk, 2452
# destinos), o que da ~99 % da potencia e nao representa a arvore real.
report_power                                 > $RPT/power_wlm.rpt
# power.rpt: redes de clock so com a carga de pinos; a arvore de clock
# (buffers e fios) so existe apos o CTS.
foreach_in_collection c [all_clocks] {
    set_load 0 [get_nets -of_objects [get_attribute $c sources]]
}
report_power                                 > $RPT/power.rpt
report_power -hierarchy -levels 2            > $RPT/power_hier.rpt

# Netlist e base de dados (para a verificacao formal da Semana 9)
change_names -rules verilog -hierarchy
write -format verilog -hierarchy -output $OUT/minisoc_top_netlist.v
write -format ddc     -hierarchy -output $OUT/minisoc_top.ddc
write_sdc $OUT/minisoc_top_mapped.sdc
set_svf -off

exit
