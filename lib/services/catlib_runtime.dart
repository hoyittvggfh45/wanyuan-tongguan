// cat 源库真消费（2026-12-24 MuseTV 审计：catlib 装了
// 没人读，cat 生态源 import 'assets://js/lib/cheerio.min.js'
// 与 require('cheerio') 全报跑不了）。
//
// 接法：JS 求值前（JsBridge.evalRaw/run 统一入口）检测脚本
// 是否引用 assets:// 或 cheerio/crypto-js，是且 catlib 已装
// 时注入模块注册表前导：catLib/*.js 各包成 CommonJS 工厂
// （ESM export{...} 改写 module.exports={...}），require
// 按 assets://js/lib/<file>、cheerio、crypto-js、cat 等
// 别名解析；用户脚本的 ESM import 语句改写成 require。
// 工厂懒执行：只在真 require 时跑 bundle，不拖慢普通源；
// 注入排在 Node 垫片之前，垫片 require 对未知模块回落
// prevRequire 即本注册表。
import 'dart:convert';

import 'system_engine_plugin.dart';

/// 脚本是否需要 catlib（assets:// 导入或 cheerio/crypto-js）。
bool scriptNeedsCatLib(String script) =>
    script.contains('assets://') ||
    RegExp(
      r"""require\(\s*['"](?:cheerio|crypto-js)['"]\s*\)""",
    ).hasMatch(script) ||
    RegExp(r"""from\s+['"](?:cheerio|crypto-js)['"]""").hasMatch(script);

/// ESM export 改写 CommonJS：export{a as b,c} →
/// module.exports={b:a,c:c}；export default X →
/// module.exports=X。只处理 bundle 尾部导出表形态。
String catLibModuleBody(String source) {
  var body = source;
  body = body.replaceAllMapped(RegExp(r'export\s*\{([^}]*)\}\s*;?\s*$'), (m) {
    final parts = <String>[];
    for (final raw in (m.group(1) ?? '').split(',')) {
      final item = raw.trim();
      if (item.isEmpty) continue;
      final asMatch = RegExp(r'^([\w$]+)\s+as\s+([\w$]+)$').firstMatch(item);
      if (asMatch != null) {
        parts.add('${asMatch.group(2)}:${asMatch.group(1)}');
      } else {
        parts.add('$item:$item');
      }
    }
    return 'module.exports={${parts.join(',')}};';
  });
  body = body.replaceAll(RegExp(r'\bexport\s+default\s+'), 'module.exports=');
  // wasm 胶水等无导出文件的全局捕获（_lib worker 同路）。
  body +=
      '\n;if(typeof CNTVModule!=="undefined"&&'
      '(!module.exports||!Object.keys(module.exports).length))'
      'module.exports=CNTVModule;';
  return body;
}

/// 模块注册表前导：[modules] 文件名→源码。require 别名：
/// assets://js/lib/<file>、./<file>、<file>、cheerio→
/// cheerio.min.js、crypto-js→crypto-js.js、cat→cat.js。
String buildModuleRegistryPrelude(Map<String, String> modules) {
  if (modules.isEmpty) return '';
  final factories = StringBuffer();
  for (final entry in modules.entries) {
    factories.writeln(
      '__hmModules[${jsonEncode(entry.key)}]=function(module,exports,require){',
    );
    factories.writeln(catLibModuleBody(entry.value));
    factories.writeln('};');
  }
  return '''
;(function(){
  var __hmModules={};
  var __hmCache={};
  $factories
  var __hmPrevRequire=(typeof globalThis.require==="function")?globalThis.require:null;
  function __hmResolve(name){
    var mod=String(name||"");
    if(mod.indexOf("assets://")===0){
      var base=mod.split("/").pop();
      if(__hmModules[base])return base;
    }
    var file=mod.split("/").pop();
    if(__hmModules[file])return file;
    if(mod==="cheerio"&&__hmModules["cheerio.min.js"])return "cheerio.min.js";
    if(mod==="crypto-js"&&__hmModules["crypto-js.js"])return "crypto-js.js";
    if(mod==="cat"&&__hmModules["cat.js"])return "cat.js";
    return "";
  }
  globalThis.require=function(name){
    var key=__hmResolve(name);
    if(key){
      if(__hmCache[key])return __hmCache[key].exports;
      var module={exports:{}};
      __hmCache[key]=module;
      __hmModules[key](module,module.exports,globalThis.require);
      return module.exports;
    }
    if(__hmPrevRequire)return __hmPrevRequire(name);
    throw new Error("当前引擎没有 "+name+" 这个模块");
  };
  globalThis.__hmLibRequire=globalThis.require;
  globalThis.__hmLibModules=__hmModules;
})();
''';
}

/// ESM import 改写 require（assets:// 与相对 _lib 路径）：
/// import x from '...' / import {a,b as c} from '...' /
/// import * as ns from '...' / import '...'。
String rewriteEsmImports(String script) {
  var out = script;
  out = out.replaceAllMapped(
    RegExp(r"""import\s+([\w$]+)\s+from\s+['"]([^'"]+)['"]\s*;?"""),
    (m) =>
        'var ${m.group(1)}=(function(){var __m=require(${jsonEncode(m.group(2))});'
        'return __m&&__m.default!==undefined?__m.default:__m;})();',
  );
  out = out.replaceAllMapped(
    RegExp(r"""import\s*\*\s+as\s+([\w$]+)\s+from\s+['"]([^'"]+)['"]\s*;?"""),
    (m) => 'var ${m.group(1)}=require(${jsonEncode(m.group(2))});',
  );
  out = out.replaceAllMapped(
    RegExp(r"""import\s*\{([^}]*)\}\s*from\s+['"]([^'"]+)['"]\s*;?"""),
    (m) {
      final names = <String>[];
      for (final raw in (m.group(1) ?? '').split(',')) {
        final item = raw.trim();
        if (item.isEmpty) continue;
        final asMatch = RegExp(r'^([\w$]+)\s+as\s+([\w$]+)$').firstMatch(item);
        names.add(
          asMatch != null ? '${asMatch.group(1)}:${asMatch.group(2)}' : item,
        );
      }
      return 'var {${names.join(',')}}=require(${jsonEncode(m.group(2))});';
    },
  );
  out = out.replaceAllMapped(
    RegExp(r"""import\s+['"]([^'"]+)['"]\s*;?"""),
    (m) => 'require(${jsonEncode(m.group(1))});',
  );
  return out;
}

Map<String, String>? _cachedScripts;
int _cachedRevision = -1;

/// 求值前注入 catlib（需要且已装才注入；没装原样返回，
/// 垫片照旧报中文跑不了，不假绿）。
Future<String> injectCatLibIfNeeded(String script) async {
  if (!scriptNeedsCatLib(script)) return script;
  final revision = SystemEngineStore.instance.installedRevision.value;
  if (_cachedScripts == null || revision != _cachedRevision) {
    _cachedScripts = await SystemEngineStore.instance.catLibScripts();
    _cachedRevision = revision;
  }
  final modules = _cachedScripts ?? const <String, String>{};
  if (modules.isEmpty) return script;
  return '${buildModuleRegistryPrelude(modules)}\n'
      '${rewriteEsmImports(script)}';
}
