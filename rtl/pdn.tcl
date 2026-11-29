# SG13cmos5l TT user tiles expose full-height Metal4 power stripes.
# The top-level grid owns TopMetal1. Keep signal and power routing in Metal1..4.
source $::env(SCRIPTS_DIR)/openroad/common/set_global_connections.tcl
set_global_connections
set_voltage_domain -name CORE -power VPWR -ground VGND
define_pdn_grid -name core -voltage_domains CORE -pins Metal4
add_pdn_stripe -grid core -layer Metal1 -width 0.44 -followpins
# Keep the 4 canonical 560-pitch TT trunks (zero overlap with the 3 SRAMs),
# plus 3 full-height corridor trunk pairs flanking core0 and la (at x~495/505,
# 705/715, 1005/1015) so every SRAM sits <=40 um from a full-height M4 trunk
# with zero M4 trunks crossing any SRAM finger zone.
add_pdn_stripe -grid core -layer Metal4 -width 2.4 -pitch 560 -spacing 8 -offset 18 -extend_to_boundary
add_pdn_stripe -grid core -layer Metal4 -width 2.4 -pitch 560 -spacing 8 -offset 492 -number_of_straps 1 -extend_to_boundary
add_pdn_stripe -grid core -layer Metal4 -width 2.4 -pitch 560 -spacing 8 -offset 702 -number_of_straps 1 -extend_to_boundary
add_pdn_stripe -grid core -layer Metal4 -width 2.4 -pitch 560 -spacing 8 -offset 1002 -number_of_straps 1 -extend_to_boundary
add_pdn_connect -grid core -layers {Metal1 Metal4}
proc reserve_row_tap {block row left right} {
    set db [ord::get_db]
    set decap [$db findMaster sg13cmos5l_decap_8]
    set spacer [$db findMaster sg13cmos5l_fill_1]
    set box [$row getBBox]
    set site [[$row getSite] getWidth]
    set width [expr {[$decap getWidth] + [$spacer getWidth]}]
    set middle [expr {($left + $right - $width) / 2}]
    set x [expr {[$box xMin] + (($middle - [$box xMin]) / $site) * $site}]
    if {$x < $left || $x + $width > $right} {
        error "No space for diffusion tap in [$row getName]"
    }
    foreach {kind master} [list TAP $decap SPACER $spacer] {
        set name PE256_${kind}_[$row getName]
        set inst [$block findInst $name]
        if {$inst eq "NULL"} {
            set inst [odb::dbInst_create $block $master $name]
            $inst setOrient R0
            $inst setLocation $x [$box yMin]
        } elseif {[[$inst getMaster] getName] ne [$master getName] ||
                  [$inst getLocation] ne [list $x [$box yMin]] ||
                  [$inst getOrient] ne "R0" || [$inst getPlacementStatus] ni {FIRM LOCKED}} {
            error "Existing diffusion tap or spacer disagrees with the floorplan at $name"
        }
        # OpenROAD removes FIRM spacers before detailed placement. LOCKED
        # preserves the diffusion tap and its paired site through that cleanup.
        $inst setPlacementStatus LOCKED
        foreach {pin supply} {VDD VPWR VSS VGND} {
            [$inst findITerm $pin] connect [$block findNet $supply]
        }
        incr x [$master getWidth]
    }
}

# Short row segments beside the outer SRAMs and the top edge above the
# right SRAM can otherwise contain only fillers along a diffusion rail.
proc tap_outer_rows {block} {
    set core [$block getCoreArea]
    set upper_row ""
    set upper_y -1
    foreach row [$block getRows] {
        if {[$row getOrient] ne "R0"} {continue}
        set box [$row getBBox]
        set at_left [expr {[$box xMin] == [$core xMin]}]
        set at_right [expr {[$box xMax] == [$core xMax]}]
        if {$at_left != $at_right} {
            reserve_row_tap $block $row [$box xMin] [$box xMax]
        } elseif {$at_left && [$box yMin] > $upper_y} {
            set upper_row $row
            set upper_y [$box yMin]
        }
    }
    set right_sram_left -1
    foreach inst [$block getInsts] {
        if {[string match RM_IHPSG13_1P_* [[$inst getMaster] getName]]} {
            set right_sram_left [expr {max($right_sram_left, [[$inst getBBox] xMin])}]
        }
    }
    if {$upper_row eq "" || $right_sram_left < 0} {error "Missing top row or SRAM"}
    reserve_row_tap $block $upper_row $right_sram_left [$core xMax]
}
# The 8x4 template puts a full-height 2.40 um Metal4 VPWR trunk just right of
# the uio_oe[7] pad column. Retract the trunk's left edge so the pad keeps
# >= 0.50 um clearance (previously only 30 nm over its M4 edge) while the
# pin stays continuous full height. All coordinates derive from the DB
# (uio_oe[7] BTerm + the located trunk) -- no hardcoded die geometry.
proc trim_tt_vpwr_trunk {block} {
    set m4 [[ord::get_db_tech] findLayer Metal4]
    set die [$block getDieArea]
    # Anchor on the uio_oe[7] pad pin instead of hardcoding 30080/30180/32480.
    set anchor [$block findBTerm uio_oe\[7\]]
    if {$anchor eq "NULL"} {error "Missing uio_oe\[7\] BTerm for TT trim"}
    set pad_right -1000000000
    foreach pin [$anchor getBPins] {
        foreach box [$pin getBoxes] {
            if {[$box getTechLayer] ne $m4} {continue}
            if {[$box xMax] > $pad_right} {set pad_right [$box xMax]}
        }
    }
    if {$pad_right < -100000000} {error "uio_oe\[7\] has no Metal4 box for TT trim"}
    # Leftmost full-height VPWR trunk at/after the pad column.
    set vpwr [$block findNet VPWR]
    if {$vpwr eq "NULL"} {error "Missing VPWR net for TT trim"}
    set old_left 1000000000
    set right -1000000000
    foreach wire [$vpwr getSWires] {
        foreach box [$wire getWires] {
            if {[$box isVia]} {continue}
            if {[$box getTechLayer] ne $m4} {continue}
            if {[$box yMin] != [$die yMin] || [$box yMax] != [$die yMax]} {continue}
            if {[$box xMin] < $pad_right} {continue}
            if {[$box xMin] < $old_left} {
                set old_left [$box xMin]
                set right [$box xMax]
            }
        }
    }
    if {$old_left > 900000000} {error "No full-height VPWR trunk at/after uio_oe\[7\] for TT trim"}
    if {($right - $old_left) != 2400} {error "Unexpected TT trunk width [expr {$right-$old_left}] (expected 2400)"}
    # Nearest M4 obstacle at/below the trunk's right edge; the retracted
    # edge keeps >= 0.50 um clearance to it. (Obstacles are M4 wire/pin
    # boxes with xMax strictly left of the trunk's own right edge, so the
    # trunk's own boxes -- which end exactly at 'right' -- never count.)
    # E.g. an M4 edge at 30150 with the trunk at [30080,32480] retracts the
    # left edge to max(30080+100, 30150+500) = 30650.
    set obs -1000000000
    foreach net [$block getNets] {
        foreach wire [$net getSWires] {
            foreach box [$wire getWires] {
                if {[$box isVia]} {continue}
                if {[$box getTechLayer] ne $m4} {continue}
                if {[$box xMax] >= $right} {continue}
                if {[$box xMax] > $obs} {set obs [$box xMax]}
            }
        }
    }
    foreach bterm [$block getBTerms] {
        foreach pin [$bterm getBPins] {
            foreach box [$pin getBoxes] {
                if {[$box getTechLayer] ne $m4} {continue}
                if {[$box xMax] >= $right} {continue}
                if {[$box xMax] > $obs} {set obs [$box xMax]}
            }
        }
    }
    set new_left [expr {max($old_left+100, $obs+500)}]
    if {$new_left >= $right} {error "TT trim leaves no VPWR trunk width (obs=$obs right=$right)"}
    # The IHP TT precheck requires a power pin at least 2.10 um wide.
    # At the template pad edge (29.91 um), 0.50 um clearance puts the
    # left edge at 30.41 um, so the right edge must reach 32.51 um.
    set new_right [expr {max($right, $new_left+2100)}]
    set stripes 0
    foreach wire [$vpwr getSWires] {
        foreach box [$wire getWires] {
            if {[$box isVia] || [$box getTechLayer] ne $m4 ||
                [$box xMin] != $old_left || [$box xMax] != $right ||
                [$box yMin] != [$die yMin] || [$box yMax] != [$die yMax]} {continue}
            odb::dbSBox_create $wire $m4 $new_left [$box yMin] $new_right [$box yMax] STRIPE
            odb::dbSBox_destroy $box
            incr stripes
        }
    }
    set full_height_pins 0
    foreach pin [[$block findBTerm VPWR] getBPins] {
        foreach box [$pin getBoxes] {
            if {[$box getTechLayer] ne $m4 ||
                [$box xMin]!=$old_left || [$box xMax]!=$right} {continue}
            # PDN generation also creates two redundant 0.20 um endpoint
            # labels. Keep just the full rectangle so Magic exports one port.
            if {[$box yMin]==[$die yMin] && [$box yMax]==[$die yMax]} {
                odb::dbBox_create $pin $m4 $new_left [$box yMin] $new_right [$box yMax]
                incr full_height_pins
            }
            odb::dbBox_destroy $box
        }
    }
    if {$stripes != 1 || $full_height_pins != 1} {
        error "Unexpected 8x4 VPWR geometry at first trunk: $stripes stripes, $full_height_pins full-height pins"
    }
}

# The SRAMs have distinct Metal4 fingers for the array and periphery
# supplies. Extend each finger into its adjacent row channel, then drop
# onto the first Metal3 rail of the same net outside the macro.
proc connect_sram_fingers {cmd code result action} {
    if {$code != 0} { return }
    set block [ord::get_db_block]
    set m4 [[ord::get_db_tech] findLayer Metal4]
    set m3 [[ord::get_db_tech] findLayer Metal3]
    set core [$block getCoreArea]
    set die [$block getDieArea]
    set left [$core xMin]
    set right [$core xMax]
    set row_height 3780
    set connected 0
    foreach netname {VPWR VGND} {
        set net [$block findNet $netname]
        set rails {}
        set trunks {}
        set macro_edges {}
        set via NULL
        foreach wire [$net getSWires] {
            foreach box [$wire getWires] {
                if {[$box isVia]} {
                    set candidate [$box getBlockVia]
                    if {$candidate ne "NULL" && [string match "via3_4_*" [$candidate getName]]} {
                        set via $candidate
                    }
                } elseif {[[$box getTechLayer] getName] eq "Metal4" && [$box yMin] == [$die yMin] && [$box yMax] == [$die yMax]} {
                    lappend trunks [expr {([$box xMin]+[$box xMax])/2}]
                }
            }
        }
        if {$via eq "NULL"} { error "Missing Metal3/Metal4 power-grid via" }
        set extension [odb::dbSWire_create $net ROUTED]
        foreach iterm [$net getITerms] {
            set inst [$iterm getInst]
            if {![string match RM_IHPSG13_1P_* [[$inst getMaster] getName]]} {continue}
            set bb [$inst getBBox]
            foreach {edge sign} [list [$bb yMin] -1 [$bb yMax] 1] {
                set offset [expr {$netname eq "VPWR" ? 21000 : 13500}]
                set desired [expr {$edge + $sign*$offset}]
                set rail_y [expr {(($desired-[$core yMin])/$row_height)*$row_height+
                                    [$core yMin]+$row_height/2}]
                lappend macro_edges $rail_y
            }
        }
        # Shared horizontal Metal3 rails are 2.4 um wide (y+-1200 dbu):
        # center-to-center spacing between the VPWR (offset 21000) and VGND
        # (offset 13500) rails is 7.5 um, leaving 5.1 um clear M3 spacing.
        foreach y [lsort -integer -unique $macro_edges] {
            odb::dbSBox_create $extension $m3 $left [expr {$y-1200}] $right [expr {$y+1200}] STRIPE
            lappend rails [list $left $right $y]
            # Two vertically offset Via3 drops per trunk crossing (y+-600):
            # double cut area / EM margin vs the single drop, still fully
            # enclosed in the 2.4 um rail (via half-size ~205 dbu).
            foreach x [lsort -integer -unique $trunks] {
                odb::dbSBox_create $extension $via $x [expr {$y-600}] STRIPE
                odb::dbSBox_create $extension $via $x [expr {$y+600}] STRIPE
            }
        }
        if {[llength $rails]!=2 || [llength [lsort -integer -unique $trunks]]<3} {
            error "Missing shared SRAM rails or full-height TT power trunks for $netname"
        }
        foreach iterm [$net getITerms] {
            set inst [$iterm getInst]
            set master [$inst getMaster]
            if {![string match RM_IHPSG13_1P_* [$master getName]]} {continue}
            set bb [$inst getBBox]
            set bottom [$bb yMin]
            set top [$bb yMax]
            foreach mpin [[$iterm getMTerm] getMPins] {
                foreach pin [$mpin getGeometry] {
                    if {[[$pin getTechLayer] getName] ne "Metal4"} {continue}
                    set x [expr {[$bb xMin]+([$pin xMin]+[$pin xMax])/2}]
                    # VDD! (periphery) straps at the bottom rail only,
                    # VDDARRAY! reaches only the top rail; VSS! spans the
                    # full macro height (yMin==0 and yMax==height) so it
                    # straps to BOTH rails: 92xVDD! bottom + 80xVDDARRAY!
                    # top + 92xVSS! bottom + 92xVSS! top = 356 connections.
                    set touches_low [expr {[$pin yMin]==0}]
                    set touches_high [expr {[$pin yMax]==[$master getHeight] && ($netname eq "VGND" || [$pin yMin]!=0)}]
                    if {!$touches_low && !$touches_high} {error "Unexpected internal SRAM power pin"}
                    set edges {}
                    if {$touches_low} {lappend edges [list 1 $bottom]}
                    if {$touches_high} {lappend edges [list 0 $top]}
                    foreach edge_pair $edges {
                        lassign $edge_pair low edge
                        set closest 1000000000
                        foreach rail $rails {
                            lassign $rail left right y
                            set distance [expr {$low ? $edge-$y : $y-$edge}]
                            if {$left <= $x-1200 && $x+1200 <= $right && $distance>1000 && $distance<$closest} {
                                set target $y
                                set closest $distance
                            }
                        }
                        if {$closest>80000} {error "No external $netname rail at SRAM finger x=$x"}
                        set inside [expr {$edge+($low ? 250 : -250)}]
                        # M4 finger spans target+-1200 so both Via3 drops at
                        # target+-600 stay enclosed (via half-size ~205 dbu).
                        odb::dbSBox_create $extension $m4 [expr {$x-1200}] [expr {min($target-1200,$inside)}] [expr {$x+1200}] [expr {max($target+1200,$inside)}] STRIPE
                        odb::dbSBox_create $extension $via $x [expr {$target-600}] STRIPE
                        odb::dbSBox_create $extension $via $x [expr {$target+600}] STRIPE
                        incr connected
                    }
                }
            }
        }
    }
    trim_tt_vpwr_trunk $block
    tap_outer_rows $block
    if {$connected != 356} {error "Expected 356 SRAM finger connections, got $connected"}
    puts "Connected $connected SRAM Metal4 power fingers to the Metal3 grid."
}
trace add execution pdngen leave connect_sram_fingers
