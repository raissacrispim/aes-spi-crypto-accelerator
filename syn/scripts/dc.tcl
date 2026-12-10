# Sintese inicial do MiniSoC AES com o Design Compiler (Semana 8).
#
# Uso: make syn   (ou: dc_shell -f syn/scripts/dc.tcl)
#
# - Biblioteca: SAED32 RVT, corner tipico (tt, 1,05 V, 25 C).
# - PLL mock e memoria sao caixas-pretas (nao sao lidos): o PLL e um modelo
#   de integracao (LIM-PLL-01) e a memoria sera uma macro de SRAM.
# - Relatorios em syn/reports/; netlist e ddc em build/syn/.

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

set OUT build/syn
set RPT syn/reports
file mkdir $OUT $OUT/WORK $RPT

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
report_timing -max_paths 10 -nworst 1 -sort_by slack -transition_time \
                                             > $RPT/timing.rpt
report_clock -attributes                     > $RPT/clocks.rpt
report_constraint -all_violators             > $RPT/constraint.rpt
report_power -hierarchy -levels 2            > $RPT/power.rpt
report_reference -hierarchy                  > $RPT/reference.rpt

# Netlist e base de dados (para a verificacao formal da Semana 9)
change_names -rules verilog -hierarchy
write -format verilog -hierarchy -output $OUT/minisoc_top_netlist.v
write -format ddc     -hierarchy -output $OUT/minisoc_top.ddc
write_sdc $OUT/minisoc_top_mapped.sdc

exit
