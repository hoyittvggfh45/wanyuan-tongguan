#!/usr/bin/env node
// 全版本热更新发布辅助（2026-12-19 用户令「所有热更新版本
// 要支持所有版本」）：一份补丁同时生成
//   1. 范围条目（min/maxBaseVersionCode+targetVersion）：
//      吃到全版本机制的新客户端，任何在范围内的已装基线
//      直接热更到目标版，版本号认目标版；
//   2. 逐基线条目（每基线一条精确 baseVersionCode+该基线
//      自己的下一补丁号）：还没吃到本机制的旧客户端只认
//      精确基线，靠这批条目吃同一份 libapp，不必整包升级。
// 逐基线条目只带 libapp（旧客户端不认补丁包/范围字段，
// 签名走 v1/v2 旧原文）；补丁包含 native/dex/python 时
// 旧客户端吃 libapp 会缺原生件，默认拒绝生成逐基线条目，
// 须先发一版纯 Dart 补丁把补丁包机制送进旧基线，再发
// 补丁包（两段式），或显式 --allow-libapp-only 自担降级。
//
// 用法：
//   node scripts/hotpatch_all_bases.mjs <entry.json> <bases.json> <out.json> [--allow-libapp-only]
// entry.json：hot_update.sh pack/pack-bundle 产出的条目
//   （可带 min/max/target/kind/files，未签名或已签名均可，
//   输出条目一律去掉 sig，逐条再跑 sign_hotpatch_entry.mjs）
// bases.json：{"202612149":8,"202612148":19} 基线→下一补丁号
// out.json：{"patches":[...],"latest":{...推送信号...}}
import { readFileSync, writeFileSync } from 'node:fs';

const [entryFile, basesFile, outFile, ...flags] = process.argv.slice(2);
if (!entryFile || !basesFile || !outFile) {
  console.error(
    '用法: node scripts/hotpatch_all_bases.mjs <entry.json> <bases.json> <out.json> [--allow-libapp-only]',
  );
  process.exit(1);
}
const entry = JSON.parse(readFileSync(entryFile, 'utf8'));
const bases = JSON.parse(readFileSync(basesFile, 'utf8'));
const allowLibappOnly = flags.includes('--allow-libapp-only');

const targetCode = entry.targetVersionCode ?? entry.baseVersionCode;
const targetVersion = entry.targetVersion ?? entry.baseVersion ?? '';
const bundleFiles = entry.files ?? [];
const needsBundle = bundleFiles.some(
  (f) =>
    f.path.startsWith('native/') ||
    f.path.startsWith('dex/') ||
    f.path.startsWith('python/') ||
    f.path.startsWith('exec/'),
);
if (needsBundle && !allowLibappOnly) {
  console.error(
    '补丁包含 native/dex/python/exec：旧客户端吃 libapp-only 会缺件。' +
      '先发纯 Dart 补丁把补丁包机制送进旧基线，再发补丁包；' +
      '确认可降级才加 --allow-libapp-only。',
  );
  process.exit(1);
}

const patches = [];
// 范围条目（新客户端）：原样保留范围/目标版/kind/files。
const rangeEntry = { ...entry };
delete rangeEntry.sig;
if (!rangeEntry.minBaseVersionCode) {
  const codes = Object.keys(bases).map(Number);
  rangeEntry.minBaseVersionCode = Math.min(...codes, entry.baseVersionCode);
}
rangeEntry.targetVersionCode = targetCode;
if (targetVersion) rangeEntry.targetVersion = targetVersion;
patches.push(rangeEntry);

// 逐基线条目（旧客户端）：精确基线+该基线补丁号，只带
// libapp 下载信息，notes 前缀目标版让用户看得到升到哪版。
const perBase = {};
for (const [baseText, patch] of Object.entries(bases)) {
  const base = Number(baseText);
  perBase[baseText] = patch;
  if (base === entry.baseVersionCode && patch === entry.patch) continue;
  const notes = targetVersion
    ? `热更新到 ${targetVersion}、${entry.notes ?? ''}`.replace(/、$/, '')
    : entry.notes ?? '';
  patches.push({
    flavor: entry.flavor,
    baseVersionCode: base,
    patch,
    flutter: entry.flutter,
    url: entry.url,
    mirrors: entry.mirrors ?? [],
    sha256: entry.sha256,
    size: entry.size,
    ...(entry.enc
      ? {
          enc: entry.enc,
          plainSha256: entry.plainSha256,
          plainSize: entry.plainSize,
        }
      : {}),
    notes,
  });
}

// 推送信号：新客户端认范围+perBase，旧客户端靠清单轮询。
const latest = {
  baseVersionCode: entry.baseVersionCode,
  patch: entry.patch,
  minBaseVersionCode: rangeEntry.minBaseVersionCode,
  ...(rangeEntry.maxBaseVersionCode
    ? { maxBaseVersionCode: rangeEntry.maxBaseVersionCode }
    : {}),
  targetVersionCode: targetCode,
  ...(targetVersion ? { targetVersion } : {}),
  perBase,
};

writeFileSync(outFile, `${JSON.stringify({ patches, latest }, null, 2)}\n`);
console.log(
  `已生成 ${patches.length} 条（范围1+逐基线${patches.length - 1}），` +
    `目标版 ${targetVersion || targetCode}；逐条跑 sign_hotpatch_entry.mjs 签名后并入 manifest，latest 写 hotpatch/latest.json`,
);
