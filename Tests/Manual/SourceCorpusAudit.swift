import Foundation
import JavaScriptCore

/// 可选、只读的规则集检查。只将限定语法的列表路径送入模拟数据，不运行外部 JS 或发出请求。
func auditSourceCorpus(at path: String) throws {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let sources = try JSONDecoder().decode([BookSource].self, from: data)
    let text = sources.filter { $0.bookSourceType == 0 }
    print("规则集：解码 \(sources.count)，不同地址 \(Set(sources.map(\.id)).count)，文本源 \(text.count)")
    var failures = 0
    for (stage, rules) in [("搜索", text.compactMap { $0.ruleSearch?.bookList }),
                           ("目录", text.compactMap { $0.ruleToc?.chapterList })] {
        var total = 0, passed = 0, explicit = 0, explicitPassed = 0
        for raw in rules {
            var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if path.lowercased().hasPrefix("@json:") { path.removeFirst(6) }
            if path.hasPrefix("$.") { path.removeFirst(2) }
            let wildcard = path.hasSuffix("[*]") || path.hasSuffix(".*")
            if wildcard { path.removeLast(path.hasSuffix("[*]") ? 3 : 2) }
            guard path.range(of: #"^(?:data|DATA|list|rows|related|books|Novels|all_book_items|booklist|chapters|mixToc)(?:\.\w+){0,6}$"#, options: .regularExpression) != nil else { continue }
            var root: Any = [["id": "first"], ["id": "second"]]
            for key in path.split(separator: ".").reversed() { root = [String(key): root] }
            let fixture = String(decoding: try JSONSerialization.data(withJSONObject: root), as: UTF8.self)
            let rows = try LegadoRuleParser.jsonObjects(from: fixture, rule: raw)
            let ok = rows.compactMap { $0["id"] as? String } == ["first", "second"]
            if wildcard { explicit += 1; if ok { explicitPassed += 1 } }
            else { total += 1; if ok { passed += 1 } }
        }
        failures += (total - passed) + (explicit - explicitPassed)
        print("\(stage)模拟数组：直接路径 \(passed)/\(total)，显式通配符 \(explicitPassed)/\(explicit)（不是联网可用率）")
    }
    try auditScriptSyntax(text)
    guard failures == 0 else { throw BookSourceError.parseError }
}

/// 只做语法检查，不执行文件中的 JS，尤其不能用 evaluateScript 来代替 JSCheckScriptSyntax。
private func auditScriptSyntax(_ sources: [BookSource]) throws {
    let context = JSGlobalContextCreate(nil)
    defer { JSGlobalContextRelease(context) }
    func valid(_ script: String) -> Bool {
        let code = JSStringCreateWithCFString(JavaScriptEngine.wrappedScript(script) as CFString)
        defer { JSStringRelease(code) }
        return JSCheckScriptSyntax(context, code, nil, 1, nil)
    }
    let stages = [("详情链接", sources.compactMap { $0.ruleSearch?.bookUrl }),
                  ("目录链接", sources.compactMap { $0.ruleBookInfo?.tocUrl }),
                  ("章节链接", sources.compactMap { $0.ruleToc?.chapterUrl })]
    var regressions = 0
    for (stage, rules) in stages {
        var total = 0, before = 0, after = 0
        for rule in rules where rule.contains("{{") {
            for segment in RuleAnalyzer.splitRule(rule) where segment.mode == .js {
                var vars: [String: Any] = [:]
                let bound = try RuleTemplate.bindJSONFields(in: segment.content, variables: &vars) { _ in 17 }
                guard bound != segment.content else { continue }
                total += 1
                let oldOK = valid(segment.content), newOK = valid(bound)
                if oldOK { before += 1 }
                if newOK { after += 1 }
                if oldOK && !newOK { regressions += 1 }
            }
        }
        print("\(stage) JS 字段模板：绑定前语法通过 \(before)/\(total)，绑定后 \(after)/\(total)（未执行）")
    }
    guard regressions == 0 else { throw BookSourceError.parseError }
}
