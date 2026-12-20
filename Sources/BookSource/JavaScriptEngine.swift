import Foundation
import JavaScriptCore
import CryptoKit
import SwiftSoup

/// JavaScript执行引擎，用于支持书源中的JS规则
class JavaScriptEngine {
    @TaskLocal static var current: JavaScriptEngine?
    static var shared: JavaScriptEngine { current ?? JavaScriptEngine() }

    static func withScope<T>(seed: String? = nil, bindings: [String: Any] = [:],
                             network: NetworkManager = .shared, headers: [String: String] = [:],
                             operation: () async throws -> T) async rethrows -> T {
        let engine = JavaScriptEngine()
        if let seed, let data = seed.data(using: .utf8),
           let values = try? JSONDecoder().decode([String: String].self, from: data) { engine.cache = values }
        engine.bindings = bindings
        engine.network = network
        engine.requestHeaders = headers
        return try await $current.withValue(engine, operation: operation)
    }

    func putVariable(_ key: String, value: String) { cache[key] = value }
    func getVariable(_ key: String) -> String { cache[key] ?? "" }

    var savedVariables: String? {
        guard let data = try? JSONEncoder().encode(cache) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    private var bindings: [String: Any] = [:]
    private var network: NetworkManager = .shared
    var requestHeaders: [String: String] = [:]
    
    // 仅本次解析操作忽略源站的自动 Cookie；脚本无权删除全局存储。
    private var cookieFreeHost: String?

    func ignoresStoredCookies(for url: URL) -> Bool {
        guard let cookieFreeHost else { return false }
        return url.host?.lowercased() == cookieFreeHost
    }

    let dom = ScriptDOM()
    private var loadedLibrary: String?
    private var context: JSContext
    private var cache: [String: String] = [:] // 全局缓存，用于java.put/get
    
    private init() {
        self.context = JSContext()!
        setupEnvironment()
    }
    
    /// 设置JavaScript执行环境
    private func setupEnvironment() {
        // 使用 JavaScriptCore 默认异常处理：由 evaluate 读取异常并交给当前书源，
        // 不在回调中吞掉异常或将脚本、请求头及响应打印到控制台。
        // 注入常用的Java对象模拟
        setupJavaObjects()
        
        // 注入常用的工具函数
        setupUtilFunctions()
        
        // 注入网络请求函数
        setupNetworkFunctions()
    }
    
    /// 设置Java对象模拟（阅读APP中的Java对象）
    private func setupJavaObjects() {
        // java对象命名空间
        context.evaluateScript("""
        var java = {
            // 与原版一样返回参数，不把书源的请求或响应写入日志。
            log: function(value) { return value; },
            ajax: function(url) {
                return _fetch(Array.isArray(url) ? url[0] : url).body();
            },
            ajaxAll: function(urls) {
                return _fetchAll(urls);
            },
            connect: function(url) {
                return _fetch(url);
            },
            put: function(key, value) {
                _putCache(key, value);
                return value;
            },
            get: function(key) {
                return _getCache(key);
            },
            getString: function(key) {
                return _getCache(key) || "";
            },
            remove: function(key) {
                return _removeCache(key);
            }
        };
        """)
    }
    
    /// 设置工具函数
    private func setupUtilFunctions() {
        // Base64编码
        let base64Encode: @convention(block) (String) -> String = { text in
            return text.data(using: .utf8)?.base64EncodedString() ?? ""
        }
        context.setObject(base64Encode, forKeyedSubscript: "base64Encode" as NSString)
        
        // Base64解码
        let base64Decode: @convention(block) (String) -> String = { encoded in
            guard let data = Data(base64Encoded: encoded),
                  let decoded = String(data: data, encoding: .utf8) else {
                return ""
            }
            return decoded
        }
        context.setObject(base64Decode, forKeyedSubscript: "base64Decode" as NSString)
        
        // MD5
        let md5: @convention(block) (String) -> String = { text in
            // 简化版MD5，实际应该使用CryptoKit
            return text.md5Hash()
        }
        context.setObject(md5, forKeyedSubscript: "md5" as NSString)

        // Android ajax 返回字符串，局部上下文保留旧 Mac 脚本使用的 .body()。
        context.evaluateScript("""
        Object.defineProperty(String.prototype, 'body', {value: function(){return this.toString()}});
        java.md5Encode = md5;
        java.md5Encode16 = function(value) { return md5(value).substring(8, 24); };
        java.base64Encode = base64Encode;
        java.base64Decode = base64Decode;
        java.timeFormat = function(ms) {
            var d = new Date(Number(ms));
            function pad(n) { return ('0' + n).slice(-2); }
            return d.getFullYear() + '-' + pad(d.getMonth()+1) + '-' + pad(d.getDate()) +
                ' ' + pad(d.getHours()) + ':' + pad(d.getMinutes()) + ':' + pad(d.getSeconds());
        };
        """)

    }

    /// 设置网络请求函数
    private func setupNetworkFunctions() {
        let removeCookie: @convention(block) (String) -> String = { [weak self] value in
            guard let self else { return "" }
            let source = self.bindings["source"] as? [String: Any]
            guard let key = source?["bookSourceUrl"] as? String,
                  let host = URL(string: key.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased(),
                  URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() == host else {
                self.context.exception = JSValue(newErrorFromMessage: "仅支持当前书源的 Cookie 隔离", in: self.context)
                return ""
            }
            self.cookieFreeHost = host
            return ""
        }
        let cookie = JSValue(newObjectIn: context)!
        cookie.setObject(removeCookie, forKeyedSubscript: "removeCookie" as NSString)
        context.setObject(cookie, forKeyedSubscript: "cookie" as NSString)

        let fetch: @convention(block) (String) -> JSValue = { [weak self] url in
            guard let self else { return JSValue() }
            do { return self.makeResponse(try self.fetchSynchronously([url]).first ?? "") }
            catch {
                self.context.exception = JSValue(newErrorFromMessage: error.localizedDescription, in: self.context)
                return JSValue(undefinedIn: self.context)
            }
        }
        context.setObject(fetch, forKeyedSubscript: "_fetch" as NSString)
        let fetchAll: @convention(block) (JSValue) -> JSValue = { [weak self] urls in
            guard let self else { return JSValue() }
            do {
                return JSValue(object: try self.fetchSynchronously(urls.toArray() as? [String] ?? []).map(self.makeResponse), in: self.context)
            } catch {
                self.context.exception = JSValue(newErrorFromMessage: error.localizedDescription, in: self.context)
                return JSValue(undefinedIn: self.context)
            }
        }
        context.setObject(fetchAll, forKeyedSubscript: "_fetchAll" as NSString)

        // _putCache - 使用self.cache
        let putCache: @convention(block) (String, String) -> Void = { [weak self] key, value in
            self?.cache[key] = value
        }
        context.setObject(putCache, forKeyedSubscript: "_putCache" as NSString)
        
        // _getCache - 先从当前variables查找，再从self.cache查找
        let getCache: @convention(block) (String) -> String? = { [weak self] key in
            guard let self = self else { return nil }

            // 1. 先尝试从当前evaluate()的variables中获取
            if let currentVars = self.context.objectForKeyedSubscript("_currentVariables"),
               !currentVars.isUndefined,
               let value = currentVars.objectForKeyedSubscript(key as NSString),
               !value.isUndefined && !value.isNull {
                return value.toString()
            }

            // 2. 再从全局cache中获取
            return self.cache[key]
        }
        context.setObject(getCache, forKeyedSubscript: "_getCache" as NSString)

        let removeCache: @convention(block) (String) -> String? = { [weak self] key in
            self?.cache.removeValue(forKey: key)
        }
        context.setObject(removeCache, forKeyedSubscript: "_removeCache" as NSString)
    }
    
    func preUpdate(_ script: String, baseURL: String, jsLib: String?) throws -> String? {
        _ = try evaluate(script, variables: ["baseUrl": baseURL], jsLib: jsLib)
        guard let value = context.objectForKeyedSubscript("book")?.forProperty("tocUrl"),
              value.isString, let url = value.toString(), !url.isEmpty else { return nil }
        if var book = bindings["book"] as? [String: Any] {
            book["tocUrl"] = url
            bindings["book"] = book
        }
        return url
    }

    private func makeResponse(_ text: String) -> JSValue {
        let object = JSValue(newObjectIn: context)!
        let body: @convention(block) () -> String = { text }
        object.setObject(body, forKeyedSubscript: "body" as NSString)
        object.setObject(body, forKeyedSubscript: "toString" as NSString)
        return object
    }

    private final class FetchResult: @unchecked Sendable {
        let lock = NSLock()
        private var result: Result<[String], Error>?
        func set(_ value: Result<[String], Error>) { lock.lock(); defer { lock.unlock() }; result = value }
        func get() -> Result<[String], Error>? { lock.lock(); defer { lock.unlock() }; return result }
    }

    private func fetchSynchronously(_ urls: [String]) throws -> [String] {
        try Task.checkCancellation()
        let box = FetchResult()
        let base = context.objectForKeyedSubscript("baseUrl")?.toString() ?? ""
        let requests = try urls.map { try SourceRequest.parse($0, baseURL: base.isEmpty ? $0 : base, headers: requestHeaders) }
        let network = self.network
        let signal = DispatchSemaphore(value: 0)
        // 不继承解析器的 JSContext；工作任务只返回 Swift 值。
        let task = Task.detached {
            do {
                var values: [String] = []
                for request in requests {
                    try Task.checkCancellation()
                    values.append(try await network.fetch(request).text)
                }
                box.set(.success(values))
            } catch { box.set(.failure(error)) }
            signal.signal()
        }
        let deadline = Date().addingTimeInterval(120)
        while signal.wait(timeout: .now() + 0.05) == .timedOut {
            if Task.isCancelled { task.cancel(); throw CancellationError() }
            if Date() >= deadline { task.cancel(); throw URLError(.timedOut) }
        }
        try Task.checkCancellation()
        return try box.get()!.get()
    }

    /// 执行JavaScript代码
    /// - Parameters:
    ///   - script: JS代码
    ///   - variables: 注入的变量（如baseUrl, result等）
    ///   - jsLib: 书源自定义JS库代码
    /// - Returns: 执行结果
    func evaluate(_ script: String, variables: [String: Any] = [:], jsLib: String? = nil, elements: [Element]? = nil) throws -> JSValue {
        try Task.checkCancellation()
        if script.contains("JavaImporter") || script.contains("Packages.") || script.contains("importClass(") {
            throw BookSourceError.unsupportedJavaScriptInRule
        }
        let variables = bindings.merging(variables) { _, new in new }
        // 每个解析操作使用独立 JSContext；put/get 通过模型 variable 跨阶段传递。
        let localContext = self.context

        // JSContext 会保留上一次异常；每次执行前清理，避免把旧错误误判为本次错误。
        localContext.exception = nil
        
        // 同一解析操作内只加载一次，避免每一行再次声明库内的 let/const。
        if let jsLib, !jsLib.isEmpty, loadedLibrary != jsLib {
            localContext.evaluateScript(jsLib)
            if let exception = localContext.exception {
                throw JavaScriptError.scriptException("书源 JS 库：" + Self.diagnostic(exception))
            }
            loadedLibrary = jsLib
        }
        
        // 将variables存储到_currentVariables，供java.get()访问
        guard let varsObject = localContext.objectForKeyedSubscript("Object")?.invokeMethod("create", withArguments: [NSNull()]),
              varsObject.isObject else { throw JavaScriptError.evaluationFailed }
        for (key, value) in variables {
            varsObject.setObject(value, forKeyedSubscript: key as NSString)
        }
        localContext.setObject(varsObject, forKeyedSubscript: "_currentVariables" as NSString)

        // 注入变量
        for (key, value) in variables {
            localContext.setObject(value, forKeyedSubscript: key as NSString)
        }
        // 不用持有 JSValue 的 Swift 闭包，避免形成 JSContext 引用环。
        if variables["result"] is [Any] {
            localContext.evaluateScript("""
                Object.defineProperties(result, {
                    toArray: {value: function(){return this.slice()}},
                    first: {value: function(){return this[0]}},
                    last: {value: function(){return this[this.length-1]}},
                    size: {value: function(){return this.length}},
                    get: {value: function(i){return this[i]}}
                });
                """)
        }
        if variables["book"] != nil {
            localContext.evaluateScript("book.putVariable = java.put; book.getVariable = java.get;")
        }

        // java.getString/getStringList 是针对当前规则内容取值，不是 java.get 的别名。
        let input: String
        if let text = variables["src"] as? String ?? variables["result"] as? String { input = text }
        else if let object = variables["result"], JSONSerialization.isValidJSONObject(object),
                let data = try? JSONSerialization.data(withJSONObject: object) {
            input = String(data: data, encoding: .utf8) ?? ""
        } else { input = "" }
        let baseURL = variables["baseUrl"] as? String ?? ""
        if dom.installed || elements != nil || script.contains("getElement") || jsLib?.contains("getElement") == true {
            dom.install(in: localContext, html: variables["html"] as? String ?? input, baseURL: baseURL, elements: elements)
        }
        let getString: @convention(block) (String) -> String = { rule in
            if input.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") || input.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") {
                return (try? LegadoRuleParser.jsonValue(from: input, rule: rule)) ?? ""
            }
            return (try? LegadoRuleParser.value(html: input, rule: rule, baseURL: baseURL)) ?? ""
        }
        let getStrings: @convention(block) (String) -> [String] = { rule in
            (try? LegadoRuleParser.values(html: input, rule: rule, baseURL: baseURL)) ?? []
        }
        localContext.objectForKeyedSubscript("java").setObject(getString, forKeyedSubscript: "getString" as NSString)
        localContext.objectForKeyedSubscript("java").setObject(getStrings, forKeyedSubscript: "getStringList" as NSString)
        if let source = localContext.objectForKeyedSubscript("source"), !source.isUndefined {
            localContext.evaluateScript("source.key = source.bookSourceUrl; source.getKey = function() { return this.bookSourceUrl; };")
        }

        defer {
            let undefined = JSValue(undefinedIn: localContext)
            localContext.setObject(undefined, forKeyedSubscript: "_currentVariables" as NSString)
            localContext.setObject(undefined, forKeyedSubscript: "__legadoScript" as NSString)
            if variables["__legadoFields"] != nil {
                localContext.setObject(undefined, forKeyedSubscript: "__legadoFields" as NSString)
            }
        }
        // 让 JS 引擎处理语句完成值。显式顶层 return 只在语法预检后选用函数体，绝不重试运行过的脚本。
        let code = Self.scriptBody(script)
        let result: JSValue?
        if code.contains("return") && !isScript(code) {
            result = localContext.evaluateScript(Self.wrappedScript(script))
        } else {
            // 直接 eval 在独立函数作用域执行书源代码，变量、响应值不拼入代码。
            localContext.setObject(code, forKeyedSubscript: "__legadoScript" as NSString)
            result = localContext.evaluateScript("(function(){return eval(__legadoScript)})()")
        }
        try Task.checkCancellation()
        if let exception = localContext.exception {
            throw JavaScriptError.scriptException(Self.diagnostic(exception))
        }
        guard let result else { throw JavaScriptError.evaluationFailed }
        return result
    }

    // 脚本可主动抛出任意响应、令牌或请求头，只向 UI 和上层日志传递已知诊断。
    private static func diagnostic(_ exception: JSValue) -> String {
        let message = exception.toString() ?? ""
        if message == "Error: 仅支持当前书源的 Cookie 隔离" { return "不能清除其他站点的 Cookie" }
        let http = "Error: HTTP错误: "
        if message.hasPrefix(http), let status = Int(message.dropFirst(http.count)), (100...599).contains(status) {
            return "脚本请求返回 HTTP \(status)"
        }
        for kind in ["SyntaxError", "ReferenceError", "TypeError", "RangeError", "URIError", "EvalError"] {
            if message.hasPrefix(kind + ":") { return kind }
        }
        return "脚本运行失败"
    }

    private func isScript(_ code: String) -> Bool {
        let text = JSStringCreateWithCFString(code as CFString)
        defer { JSStringRelease(text) }
        return JSCheckScriptSyntax(context.jsGlobalContextRef, text, nil, 1, nil)
    }

    static func wrappedScript(_ script: String) -> String {
        "(function() {\n" + scriptBody(script) + "\n})()"
    }

    private static func scriptBody(_ script: String) -> String {
        let text = script.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix(".") { return "result" + text }
        if text.hasPrefix("{"), text.hasSuffix("}") { return "(" + text + ")" }
        return text
    }

    /// 执行JavaScript规则并返回字符串结果
    func evaluateRule(_ rule: String, variables: [String: Any] = [:], jsLib: String? = nil) throws -> String {
        let result = try evaluate(rule, variables: variables, jsLib: jsLib)
        if result.isNull || result.isUndefined { return "" }
        
        // 转换为字符串
        if result.isString {
            return result.toString()
        } else if result.isNumber {
            return result.toString()
        } else if result.isArray {
            // 如果是数组，返回第一个元素
            if let first = result.atIndex(0) {
                return first.toString()
            }
        }
        
        return result.toString()
    }
    
    /// 解析并执行JS规则
    /// - Parameters:
    ///   - rule: 规则字符串（可能包含@js:、<js>等前缀）
    ///   - html: HTML内容
    ///   - baseUrl: 基础URL
    /// - Returns: 解析结果
    func parseJSRule(_ rule: String, html: String, baseUrl: String, jsLib: String? = nil) throws -> String {
        var script = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        
        // 移除JS标记
        if script.hasPrefix("@js:") {
            script = String(script.dropFirst(4))
        } else if script.hasPrefix("<js>") && script.hasSuffix("</js>") {
            script = String(script.dropFirst(4).dropLast(5))
        } else if script.hasPrefix("{{") && script.hasSuffix("}}") {
            script = String(script.dropFirst(2).dropLast(2))
            if script.hasPrefix("@js") {
                script = String(script.dropFirst(3))
            }
        }
        
        script = script.trimmingCharacters(in: .whitespacesAndNewlines)
        
        // 准备变量
        let variables: [String: Any] = [
            "result": html,           // 当前HTML内容
            "baseUrl": baseUrl,       // 基础URL
            "html": html              // HTML别名
        ]
        
        return try evaluateRule(script, variables: variables, jsLib: jsLib)
    }
}

/// JavaScript执行错误
enum JavaScriptError: Error, LocalizedError {
    case evaluationFailed
    case scriptException(String)
    case invalidResult
    
    var errorDescription: String? {
        switch self {
        case .evaluationFailed:
            return "JavaScript执行失败"
        case .scriptException(let message):
            return "JavaScript异常: \(message)"
        case .invalidResult:
            return "JavaScript返回了无效结果"
        }
    }
}

// MARK: - String扩展：MD5

extension String {
    func md5Hash() -> String {
        let digest = Insecure.MD5.hash(data: Data(utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
