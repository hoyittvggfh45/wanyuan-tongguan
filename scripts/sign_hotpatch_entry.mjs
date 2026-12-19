#!/usr/bin/env node
// 热补丁清单条目签名（2026-12-17 核查 C-P1）：清单经第三方
// 镜像下发，条目必须带 ECDSA P-256 签名，壳内公钥钉死验签
// （lib/services/hot_update.dart kHotPatchPublicKeyJwk）。
// 私钥只在发布机签名备份目录，不入仓不进包：
//   HOTPATCH_SIGN_KEY=~/workspace/hongmeng/signing_backup_wanyuan_20261210/hotpatch-signing-key.pem
// 用法：node scripts/sign_hotpatch_entry.mjs <manifest-entry.json>
// 就地给条目加 sig 字段（raw r||s base64url）。签名原文与
// 壳侧 hotPatchEntryCanonical 一字不差。
import { createSign, createPrivateKey } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';

const file = process.argv[2];
if (!file) {
  console.error('用法: node scripts/sign_hotpatch_entry.mjs <manifest-entry.json>');
  process.exit(1);
}
const keyPath = (process.env.HOTPATCH_SIGN_KEY ||
  '~/workspace/hongmeng/signing_backup_wanyuan_20261210/hotpatch-signing-key.pem')
  .replace(/^~\//, `${homedir()}/`);
const entry = JSON.parse(readFileSync(file, 'utf8'));
const urls = [entry.url, ...(entry.mirrors ?? [])].filter(Boolean);
// 加密补丁（enc=hmenc1）签 hotpatch-v2 原文，带 enc/plainSha256/
// plainSize 防降级；明文条目签 v1（旧补丁过渡）。与壳侧
// hotPatchEntryCanonicalV2 一字不差。
// 全版本/补丁包字段（范围/目标版/kind/文件清单/权限）签
// hotpatch-v3，镜像改范围/目标版/塞文件都过不了验签；
// 与壳侧 hotPatchEntryCanonicalV3 一字不差。
const hasV3 = (entry.minBaseVersionCode ?? 0) > 0 ||
  (entry.maxBaseVersionCode ?? 0) > 0 ||
  (entry.targetVersionCode ?? 0) > 0 ||
  (entry.targetVersion ?? '') !== '' ||
  (entry.kind ?? '') !== '' ||
  (entry.files ?? []).length > 0 ||
  (entry.permissions ?? []).length > 0;
const canonical = hasV3 ? [
  'hotpatch-v3',
  entry.flavor,
  String(entry.baseVersionCode),
  String(entry.patch),
  entry.flutter,
  String(entry.sha256).toLowerCase(),
  String(entry.size),
  ...urls,
  entry.notes ?? '',
  entry.enc ?? '',
  String(entry.plainSha256 ?? '').toLowerCase(),
  String(entry.plainSize ?? 0),
  String(entry.minBaseVersionCode ?? 0),
  String(entry.maxBaseVersionCode ?? 0),
  entry.targetVersion ?? '',
  String(entry.targetVersionCode ?? 0),
  entry.kind ?? '',
  ...(entry.files ?? []).map(
    (f) => `${f.path}:${String(f.sha256).toLowerCase()}:${f.size}`,
  ),
  ...(entry.permissions ?? []).map((perm) => `perm:${perm}`),
].join('\n') : entry.enc === 'hmenc1' ? [
  'hotpatch-v2',
  entry.flavor,
  String(entry.baseVersionCode),
  String(entry.patch),
  entry.flutter,
  String(entry.sha256).toLowerCase(),
  String(entry.size),
  ...urls,
  entry.notes ?? '',
  entry.enc,
  String(entry.plainSha256).toLowerCase(),
  String(entry.plainSize),
].join('\n') : [
  'hotpatch-v1',
  entry.flavor,
  String(entry.baseVersionCode),
  String(entry.patch),
  entry.flutter,
  String(entry.sha256).toLowerCase(),
  String(entry.size),
  ...urls,
  // HOTPATCH_LEGACY=1 时不带 notes 行：148 补丁5 须旧原文
  // 签名，已装补丁4 的旧验签代码才认（补丁6 起去掉此开关）。
  ...(process.env.HOTPATCH_LEGACY === '1' ? [] : [entry.notes ?? '']),
].join('\n');
const signer = createSign('SHA256');
signer.update(canonical);
entry.sig = signer.sign(
  { key: createPrivateKey(readFileSync(keyPath, 'utf8')),
    dsaEncoding: 'ieee-p1363' },
).toString('base64url');
writeFileSync(file, `${JSON.stringify(entry, null, 2)}\n`);
console.log(`已签名 ${file}: patch=${entry.patch} sig=${entry.sig.slice(0, 16)}…`);
