# ============================================================================
# 微型调试器 bp - 命令说明与示例
# ============================================================================
#
# 用法: 在需要暂停执行的位置插入 bp 命令，可选一个标签（字符串）用于区分不同断点。
#       例如: bp "loop_start"
#
# 当程序运行到 bp 时，会进入交互式提示符，格式为: 调用者/标签> 
# 在提示符下可输入以下内置命令（长短名均可）：
#
#   continue / c   - 继续执行程序，直到下一个断点或结束。
#   info / i       - 显示当前过程的所有局部变量（等价于执行 info locals）。
#   disable / d    - 禁用当前断点（将该标签加入跳过列表），之后遇到该标签的断点将不再暂停。
#                    （注意：输入后仍停留在交互状态，需要手动输入 continue 继续执行。）
#   enable / e     - 启用当前断点（从跳过列表中移除该标签），后续遇到该标签会再次暂停。
#   list / l       - 列出所有已被禁用的断点标签。
#
#   此外，您可以直接输入任意 Tcl 命令，它将在调用者的上下文中执行（类似于 uplevel 1）。
#   例如：修改变量 "set i 100"、打印变量 "puts $var"、执行过程等。
#
# ============================================================================
# 示例场景：调试一个循环
# ============================================================================
#
#   for {set i 0} {$i < 10} {incr i} {
#       bp "loop"          ;# 设置断点，标签为 "loop"
#       puts "i = $i"
#       # ... 其他代码 ...
#   }
#
# 运行脚本后，第一次进入循环时会暂停，提示符为: 过程名/loop> 
# 您可以：
#   - 输入 "i" 查看局部变量，看到 i 的当前值。
#   - 输入 "set i 5" 将 i 修改为 5，以跳过某些迭代。
#   - 输入 "disable" 禁用该断点，然后输入 "continue" 继续执行，后续所有迭代将不再暂停。
#   - 输入 "enable" 重新启用断点（仅当之前禁用过），下次循环会再次暂停。
#   - 输入 "list" 查看当前有哪些断点被全局禁用。
#   - 输入 "c" 直接继续执行，不做任何修改。
#
# 注意：所有断点共享一个全局列表 ::bp_skip，用于存储被禁用的标签。
#       您可以手动修改该列表以批量控制断点，例如：
#         set ::bp_skip [list "loop" "init"]   ;# 禁用标签为 "loop" 和 "init" 的断点
#         set ::bp_skip [lreplace $::bp_skip 0 0]  ;# 移除第一个禁用的标签
# ============================================================================

proc bp {{s {}}} {
    # 初始化全局跳过列表
    if {![info exists ::bp_skip]} {
        set ::bp_skip [list]
    } elseif {[lsearch -exact $::bp_skip $s] >= 0} {
        return   ;# 当前标签被禁用，直接跳过
    }

    # ---- 安全获取调用者名称 ----
    set stack [info level]
    if {$stack > 1} {
        # 存在调用者（上级过程），获取过程名
        set caller [lindex [info level [expr {$stack - 1}]] 0]
    } else {
        # 没有调用者，即从全局作用域调用
        set caller "(global)"
    }

    while {1} {
        puts -nonewline "$caller/$s> "
        flush stdout
        gets stdin line

        # ---- 内置命令（统一长短名） ----
        # 继续执行
        if {$line eq "continue" || $line eq "c"} {
            puts "continuing.."
            break
        }

        # 显示局部变量（等同于 info locals）
        if {$line eq "info" || $line eq "i"} {
            set line "info locals"
            # 继续交由通用执行处理
        }

        # 禁用当前断点
        if {$line eq "disable" || $line eq "d"} {
            if {[lsearch -exact $::bp_skip $s] < 0} {
                lappend ::bp_skip $s
                puts "Breakpoint '$s' disabled (will be skipped)."
            } else {
                puts "Breakpoint '$s' was already disabled."
            }
            continue   ;# 停留在交互状态，等待用户输入 continue
        }

        # 启用当前断点
        if {$line eq "enable" || $line eq "e"} {
            set idx [lsearch -exact $::bp_skip $s]
            if {$idx >= 0} {
                set ::bp_skip [lreplace $::bp_skip $idx $idx]
                puts "Breakpoint '$s' enabled."
            } else {
                puts "Breakpoint '$s' was not disabled."
            }
            continue
        }

        # 列出所有禁用的断点
        if {$line eq "list" || $line eq "l"} {
            if {[llength $::bp_skip] == 0} {
                puts "No disabled breakpoints."
            } else {
                puts "Disabled breakpoints: $::bp_skip"
            }
            continue
        }

        # ---- 执行用户输入的任意 Tcl 命令 ----
        catch {uplevel 1 $line} result
        puts $result
    }
}