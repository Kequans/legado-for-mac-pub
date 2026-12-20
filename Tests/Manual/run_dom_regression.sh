#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/legado-clang-cache}"
export SWIFT_MODULECACHE_PATH="${SWIFT_MODULECACHE_PATH:-/tmp/legado-swift-cache}"
swift build
bin_dir="$(swift build --show-bin-path)"
swiftc -I "$bin_dir/Modules" -I .build/checkouts/swift-atomics/Sources/_AtomicsShims/include \
  -I .build/checkouts/GRDB.swift/Sources/CSQLite \
  Sources/BookSource/{RSSSourceEngine,BookSourceEngine,LegacyRuleEvaluator,LegadoRuleParser,RuleAnalyzer,RulePipeline,ScriptDOM,RuleConnector,JavaScriptEngine,RuleTemplate,SourceRequest,SourcePagination,JSONPathEvaluator,XPathRuleEvaluator}.swift \
  Sources/Models/*.swift Sources/ViewModels/ReaderViewModel.swift Sources/Config/AppConfig.swift \
  Sources/Utils/{FileUtils,Config,NotificationExtensions,TXTImporter,BookImportService,ChapterMatcher}.swift Sources/Database/*.swift Sources/Network/NetworkManager.swift \
  Tests/Manual/RulePipelineRegression.swift Tests/Manual/SourceCorpusAudit.swift Tests/Manual/ReaderStabilityRegression.swift Tests/Manual/DOMRuleRegression.swift Tests/Manual/AdvancedRuleRegression.swift Tests/Manual/test_rss_engine.swift \
  "$bin_dir"/GRDB.build/*.o "$bin_dir"/SwiftSoup.build/*.o "$bin_dir"/Atomics.build/*.o "$bin_dir"/LRUCache.build/*.o "$bin_dir"/_AtomicsShims.build/src/*.o \
  -o "$bin_dir/dom-rule-regression"
"$bin_dir/dom-rule-regression"
