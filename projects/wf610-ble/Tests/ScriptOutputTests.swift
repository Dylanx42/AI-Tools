#if WF610_SCRIPT_OUTPUT_TESTS
import Foundation

// 在项目目录离线测试菜单栏脚本输出，不启动应用或读取串口。
// mkdir -p .build && build=$(mktemp -d "$PWD/.build/output.XXXXXXXX") && \
// TMPDIR="$build" swiftc -module-cache-path "$build/modules" -parse-as-library -D WF610_SCRIPT_OUTPUT_TESTS \
//   Sources/WF610BLEApp.swift Tests/ScriptOutputTests.swift -o "$build/ScriptOutputTests" && \
// "$build/ScriptOutputTests"
@main
enum ScriptOutputTests {
    static let size = 1 << 20
    static let normal = "第一行\r\n操作  成功 中文\r\n \t\r\n"

    static func emit(_ mode: String) -> Never {
        // 如果父进程先等待而堵满管道，只有这个合成子进程会自行退出。
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { _exit(124) }
        let out = FileHandle.standardOutput
        let err = FileHandle.standardError
        switch mode {
        case "--large":
            out.write(Data(repeating: 0x41, count: size))
            err.write(Data(repeating: 0x42, count: size))
        case "--normal":
            out.write(Data(normal.utf8))
        case "--invalid":
            out.write(Data("前文 ".utf8))
            err.write(Data([0xFF]))
            err.write(Data(" 后文\r\n".utf8))
            exit(23)
        default:
            exit(2)
        }
        exit(0)
    }

    static func main() {
        let args = CommandLine.arguments
        if args.count > 1 { emit(args[1]) }
        let executable = URL(fileURLWithPath: args[0]).path
        var failures = 0
        func check(_ passed: Bool, _ label: String) {
            if !passed {
                print("失败：\(label)")
                failures += 1
            }
        }

        let (ok, text) = runShell([executable, "--normal"])
        check(ok == 0 && text == normal, "中文、空格、换行和成功退出码")
        check(scriptSummary(text) == "操作  成功 中文", "CRLF 和末尾空白行")
        check(scriptSummary("甲\n乙\n") == "乙", "LF")
        check(scriptSummary("甲\r乙\r") == "乙", "单独的 CR")
        check(scriptSummary("甲\u{2028}乙\u{2029}丙") == "丙", "Unicode 换行")
        check(scriptSummary("") == "完成" && scriptSummary(" \t\r\n ") == "完成", "空输出和纯空白")

        let limit = String(repeating: "甲", count: 180)
        check(scriptSummary(limit) == limit, "180 字末行不截断")
        let end = String(repeating: "🍃", count: 178) + "好"
        check(scriptSummary("前行\r\n甲乙" + end) == "…" + end, "长通知保留末尾，不切断字符")

        let (error, damaged) = runShell([executable, "--invalid"])
        check(error == 23, "非零退出码")
        check(damaged == "前文 \u{FFFD} 后文\r\n", "坏字节替换并保留两侧中文")

        let (status, large) = runShell([executable, "--large"])
        check(scriptSummary(large) == "…" + String(repeating: "B", count: 179), "无换行大输出的通知有界")
        check(status == 0, "大输出子进程退出码 \(status)（124 表示超时）")
        check(large == String(repeating: "A", count: size) + String(repeating: "B", count: size),
              "标准输出和标准错误各 1 MiB，合并后内容完整")
        if failures > 0 { exit(1) }
        print("菜单栏脚本输出离线测试通过")
    }
}
#endif
