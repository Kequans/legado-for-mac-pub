import Foundation
import SwiftSoup
import JavaScriptCore

/// 只读 DOM 桥。脚本得到本次求值的节点序号，不暴露 Swift 对象或任意方法调用。
final class ScriptDOM {
    private(set) var installed = false
    private var nodes: [Element] = []

    private func register(_ items: [Element]) -> [Int] {
        let start = nodes.count
        nodes.append(contentsOf: items)
        return Array(start..<nodes.count)
    }

    func install(in context: JSContext, html: String, baseURL: String, elements: [Element]?) {
        installed = true
        nodes.removeAll(keepingCapacity: true)
        let select: @convention(block) (Int, String) -> [Int] = { [weak self] index, rule in
            guard let self else { return [] }
            if index == -1 {
                return self.register((try? LegadoRuleParser.selectElements(html: html, rule: rule, baseURL: baseURL)) ?? [])
            }
            guard self.nodes.indices.contains(index) else { return [] }
            return self.register((try? LegacyRuleEvaluator.selectElements(in: self.nodes[index], rule: rule)) ?? [])
        }
        let read: @convention(block) (Int, String, String) -> String = { [weak self] index, method, key in
            guard let self, self.nodes.indices.contains(index) else { return "" }
            let element = self.nodes[index]
            switch method {
            case "text": return (try? element.text()) ?? ""
            case "html": return (try? element.html()) ?? ""
            case "outerHtml": return (try? element.outerHtml()) ?? ""
            case "attr": return (try? element.attr(key)) ?? ""
            default: return ""
            }
        }
        context.setObject(select, forKeyedSubscript: "__selectDOM" as NSString)
        context.setObject(read, forKeyedSubscript: "__readDOM" as NSString)
        context.setObject(elements.map(register), forKeyedSubscript: "__domRows" as NSString)
        context.evaluateScript("""
            (function(){
                function node(i) {
                    return {__legadoNode:i,
                        text:()=>__readDOM(i,'text',''), html:()=>__readDOM(i,'html',''),
                        outerHtml:()=>__readDOM(i,'outerHtml',''), toString:()=>__readDOM(i,'outerHtml',''),
                        attr:key=>__readDOM(i,'attr',key), select:rule=>list(__selectDOM(i,rule))};
                }
                function list(ids) {
                    const items = ids.map(node);
                    return Object.assign(items, {first:()=>items[0], last:()=>items[items.length-1],
                        get:i=>items[i], size:()=>items.length, toArray:()=>items.slice()});
                }
                java.getElements = rule=>list(__selectDOM(-1,rule));
                java.getElement = rule=>java.getElements(rule).first() || null;
                if (__domRows) result = list(__domRows);
            })()
            """)
    }

    func selected(_ result: JSValue) -> [Element]? {
        guard !nodes.isEmpty, result.isObject else { return nil }
        func element(_ item: JSValue?) -> Element? {
            guard let item, item.isObject, let id = item.forProperty("__legadoNode"), id.isNumber else { return nil }
            let index = Int(id.toInt32())
            return nodes.indices.contains(index) ? nodes[index] : nil
        }
        if !result.isArray { return element(result).map { [$0] } }
        let count = Int(result.forProperty("length").toInt32())
        guard count > 0, element(result.atIndex(0)) != nil else { return nil }
        return (0..<count).compactMap { element(result.atIndex($0)) }
    }
}
