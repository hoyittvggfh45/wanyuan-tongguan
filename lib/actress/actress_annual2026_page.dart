import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'actress_adapter_repository.dart';
import 'actress_avatar.dart' show ActressAvatarImage;
import 'actress_av_style.dart';
import 'actress_library_db.dart';
import 'actress_models.dart';
import 'actress_javbus_web.dart';
import 'actress_onewk_web.dart' show onewkDefaultFetch;
import 'actress_work_detail_page.dart';
import 'javdb_api.dart' show JavdbActor, JavdbApiClient;
import 'javdb_view.dart' show JavdbActorPage;
import 'code_meta_section.dart';

/// JavDB 2026 年度盘点（2026-12-30 用户令「排行榜按照这个写
/// 一下要一模一样」+ 爬取侧真数据清单
/// ~/workspace/javdb_reports2026_20261230/REPORT.md，来源
/// javdb.com/reports/2026，数据截至 2026-12-23）。
/// 栏目顺序照原页：总览、五冠王、神作综合、想看、热播、
/// 经典翻红、涨粉女优、新人、劳模、零踩雷、厂牌、番号
/// 前缀、每月冠军。番号/名字对库内作品女优，点作品卡进整页
/// 详情播放（库里没的走 byCode 详情自动补链口径，不编造
/// 封面/标题），点女优卡页内下钻。逐部磁力爬取回来后另行
/// 合并，本页数据接口即下方常量表，换数据只改表。
const annual2026Overview = (newFilms: 42776, actresses: 7638, makers: 800);

const annual2026Champions = <({String label, String value, String sub})>[
  (label: '最佳影片', value: 'SNOS-334', sub: '瀬戸環奈 · 4.71'),
  (label: '人气女神', value: '彩月七緒', sub: ''),
  (label: '超级新人', value: '小松空', sub: ''),
  (label: '王牌厂牌', value: 'マドンナ', sub: ''),
  (label: '经典翻红', value: 'FMDL-013', sub: ''),
];

const annual2026WorkSections = <({String title, List<String> codes})>[
  (
    title: '神作综合 TOP20',
    codes: [
      'SNOS-334',
      'JUR-615',
      'PRWF-017',
      'MNGS-060',
      'DASS-787',
      'JUR-897',
      'DLDSS-493',
      'MIDA-574',
      'MNGS-079',
      'FC2-4889513',
      'FC2-4828968',
      'FC2-4901244',
      'ADN-796',
      'MVSD-696',
      'NPJS-268',
      'MNGS-067',
      'MIDA-459',
      'HMN-898',
      'MIKR-089',
      'START-660',
    ],
  ),
  (
    title: '想看 TOP10',
    codes: [
      'SNOS-334',
      'MIDA-574',
      'DASS-787',
      'MVSD-696',
      'JUR-615',
      'ABF-308',
      'PRWF-017',
      'NPJS-268',
      'SNOS-177',
      'CAWD-900',
    ],
  ),
  (
    title: '热播 TOP10',
    codes: [
      'SNOS-334',
      'MIDA-574',
      'FC2-4881299',
      'FC2-4828968',
      'DASS-787',
      'JUR-615',
      'SNOS-461',
      'ABF-306',
      'FC2-4894253',
      'IPZZ-703',
    ],
  ),
  (
    title: '经典翻红 TOP10',
    codes: [
      'FMDL-013',
      'Blackedraw.2025.09.08',
      'MD0250-1',
      'FC2-4048938',
      'FC2-4819241',
      'GOJU-306',
      'SDDE-758',
      'MDCN0001',
      'DASS-832',
      'FC2-3757674',
    ],
  ),
];

const annual2026ActressSections = <({String title, List<String> names})>[
  (
    title: '涨粉女优 TOP20',
    names: [
      '彩月七緒',
      '瀬戸環奈',
      '小松空',
      '紫堂るい',
      '早坂奏音',
      '三澄寧々',
      '井上もも',
      '清野咲',
      '柏木ふみか',
      '七海蒂娜',
      '小野坂ゆいか',
      '愛花未满',
      '博多彩葉',
      '三佳詩',
      '栗宮双叶',
      'ひなの花音',
      '石川澪',
      '白上咲花',
      '宮下玲奈',
      'いち花',
    ],
  ),
  (
    title: '新人 TOP10',
    names: [
      '小松空',
      '早坂奏音',
      '井上もも',
      '博多彩葉',
      'いち花',
      '林芽依',
      '雛形みくる',
      '鈴木希',
      '三比菜々美',
      '久遠美緒',
    ],
  ),
  (
    title: '劳模 TOP10',
    names: [
      '逢沢みゆ',
      '小野坂ゆいか',
      '糸井瑠花',
      '波多野结衣',
      '宍戸里帆',
      '北岡果林',
      '羽月乃蒼',
      '花守夏歩',
      '依本しおり',
      '九井苏娜欧',
    ],
  ),
  (
    title: '零踩雷 TOP10',
    names: [
      '七海蒂娜',
      '清野咲',
      '田中柠檬',
      '石川澪',
      '彩月七緒',
      '三比菜々美',
      '坂道美琉',
      '橘玛丽',
      '瀬戸環奈',
      '青空光',
    ],
  ),
];

const annual2026Makers = [
  'マドンナ',
  'S1 NO.1 STYLE',
  'MOODYZ',
  'SOD Create',
  'IDEA POCKET',
  'ダスッ！',
  'KMP',
  '蚊香社',
  'Attackers',
  'Hunter',
];

const annual2026Prefixes = [
  'SNOS',
  'JUR',
  'MIDA',
  'IPZZ',
  'START',
  'ABF',
  'DASS',
  'DLDSS',
  'HMN',
  'FNS',
];

/// 厂牌代表番号前缀（厂牌卡标识图按前缀取库内代表作封面，
/// 取不到走占位不编造 logo）。
const annual2026MakerPrefixes = <String, String>{
  'マドンナ': 'JUR',
  'S1 NO.1 STYLE': 'SNOS',
  'MOODYZ': 'MIDA',
  'SOD Create': 'START',
  'IDEA POCKET': 'IPZZ',
  'ダスッ！': 'DASS',
  'KMP': 'MNGS',
  '蚊香社': 'HMN',
  'Attackers': 'ADN',
  'Hunter': 'HUNTA',
};

/// 封面表按番号取封面（大小写不敏感），没有回空串。
String annualCoverFor(Map<String, String> covers, String code) =>
    covers[code.trim().toUpperCase()] ?? '';

/// 在线库搜索结果里按番号精确挑封面（vodId 大小写不敏感，
/// pic 非空才认），挑不到回空走补全源。
String annualRemoteCoverPick(List<dynamic> items, String code) {
  for (final row in items) {
    if (row is! Map) continue;
    if ((row['vodId'] ?? '').toString().toLowerCase() ==
        code.trim().toLowerCase()) {
      final pic = (row['pic'] ?? '').toString().trim();
      if (pic.isNotEmpty) return pic;
    }
  }
  return '';
}

/// 每月冠军（1-12 月顺序）。
const annual2026MonthlyChampions = [
  'JUR-615',
  'DASS-787',
  'MIKR-082',
  'MIDA-574',
  'FC2-4901244',
  'MNGS-060',
  'MVSD-696',
  'SNOS-334',
  'IPZZ-916',
  'PRWF-017',
  'MNGS-079',
  'ADN-796',
];

/// 名次徽标色：前三金银铜，其余深底（照原页名次样式）。
Color annualRankColor(int rank) => switch (rank) {
  1 => const Color(0xFFD4A017),
  2 => const Color(0xFFC0C0C0),
  3 => const Color(0xFFCD7F32),
  _ => const Color(0x99000000),
};

class Annual2026Page extends StatefulWidget {
  const Annual2026Page({
    super.key,
    required this.repository,
    required this.persons,
    required this.onOpenPerson,
    this.coverLoader,
    this.actorSearch,
    this.coverSearch,
  });

  final AppRepository repository;

  /// 库内女优（榜单候选池），名字对库内头像/下钻用。
  final List<ActressPerson> persons;
  final void Function(ActressPerson person) onOpenPerson;

  /// 测试注入封面表；生产走库内批量查+补全源+落盘缓存。
  final Future<Map<String, String>> Function()? coverLoader;

  /// 测试注入在线补源；生产走 JavDB 网站按名/番号补
  /// （2026-12-31 用户令「库内没有网站上不是有吗」）。
  final Future<JavdbActor?> Function(String name)? actorSearch;
  final Future<String> Function(String code)? coverSearch;

  @override
  State<Annual2026Page> createState() => _Annual2026PageState();
}

class _Annual2026PageState extends State<Annual2026Page> {
  Map<String, String> _covers = const {};
  Map<String, String> _prefixCovers = const {};

  /// 在线补到的女优（名字 → JavDB 演员 id/头像），落盘
  /// 本地覆盖层下次秒显，不改库本体。
  Map<String, JavdbActor> _onlineActors = const {};
  final _javdb = JavdbApiClient();

  AppRepository get repository => widget.repository;
  List<ActressPerson> get persons => widget.persons;
  void Function(ActressPerson person) get onOpenPerson => widget.onOpenPerson;

  @override
  void initState() {
    super.initState();
    unawaited(_loadCovers());
    unawaited(_loadOnlineActors());
  }

  List<String> get _allCodes => {
    for (final section in annual2026WorkSections) ...section.codes,
    ...annual2026MonthlyChampions,
    for (final c in annual2026Champions)
      if (RegExp(r'^[A-Z]').hasMatch(c.value)) c.value,
  }.toList();

  /// 封面链：落盘缓存先上屏，库内按番号批量查真封面，
  /// 库里没的走 JavBus 补全源取封面并落盘缓存下次直显。
  Future<void> _loadCovers() async {
    if (widget.coverLoader != null) {
      final covers = await widget.coverLoader!();
      if (mounted) setState(() => _covers = covers);
      return;
    }
    final codes = _allCodes;
    final prefixes = {
      ...annual2026MakerPrefixes.values,
      ...annual2026Prefixes,
    }.toList();
    Map<String, String> cached = {};
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('annual2026_covers_v2') ?? '';
      if (raw.isNotEmpty) {
        cached = {
          for (final e in (jsonDecode(raw) as Map).entries)
            e.key.toString(): e.value.toString(),
        };
      }
    } catch (_) {}
    if (mounted && cached.isNotEmpty) {
      setState(() => _covers = cached);
    }
    final fromDb = await dbCoversForCodes(codes);
    final prefixCovers = await dbCoversForPrefixes(prefixes);
    var merged = {...cached, ...fromDb};
    if (mounted) {
      setState(() {
        _covers = merged;
        _prefixCovers = prefixCovers;
      });
    }
    // 在线库路（2026-12-30 用户再截图仍无图定根）：本地
    // 工作库没下载/在线模式时 dbCovers 恒空，封面不能只靠
    // 本地库——按番号走库桥 search（在线分片/本地同路），
    // 不等在线库全量加载，逐个回来逐个上屏。
    final remoteMissing = [
      for (final code in codes)
        if ((merged[code.toUpperCase()] ?? '').isEmpty) code,
    ];
    var remoteCursor = 0;
    Future<void> remoteWorker() async {
      while (remoteCursor < remoteMissing.length) {
        final code = remoteMissing[remoteCursor++];
        try {
          final result = await ActressLibraryDbFallback.shared
              .handle({'op': 'search', 'q': code, 'page': 1})
              .timeout(const Duration(seconds: 8));
          final pic = annualRemoteCoverPick(
            result['items'] as List? ?? const [],
            code,
          );
          if (pic.isNotEmpty) {
            merged = {...merged, code.toUpperCase(): pic};
            if (mounted) setState(() => _covers = merged);
          }
        } catch (_) {}
      }
    }

    await Future.wait([for (var i = 0; i < 6; i++) remoteWorker()]);
    // JavDB 网站段（2026-12-31 用户截图经典翻红只出第一
    // 张）：库内/在线库都没的番号去 JavDB 按番号搜封面，
    // 非标准番号（MD0250-1、Blackedraw.2025.09.08）也补，
    // 不再被标准番号正则挡在补全外。
    final javdbMissing = [
      for (final code in codes)
        if ((merged[code.toUpperCase()] ?? '').isEmpty) code,
    ];
    var javdbCursor = 0;
    Future<void> javdbWorker() async {
      while (javdbCursor < javdbMissing.length && mounted) {
        final code = javdbMissing[javdbCursor++];
        try {
          final cover = await (widget.coverSearch ??
                  _javdb.searchCoverByCodeWeb)(code)
              .timeout(const Duration(seconds: 15));
          if (cover.isNotEmpty) {
            merged = {...merged, code.toUpperCase(): cover};
            if (mounted) setState(() => _covers = merged);
          }
        } catch (_) {}
      }
    }

    await Future.wait([for (var i = 0; i < 4; i++) javdbWorker()]);
    final missing = [
      for (final code in codes)
        if ((merged[code.toUpperCase()] ?? '').isEmpty &&
            RegExp(r'^[A-Z]+-\d').hasMatch(code))
          code,
    ];
    var cursor = 0;
    Future<void> worker() async {
      while (cursor < missing.length) {
        final code = missing[cursor++];
        try {
          final info = await javbusInfoForCode(
            onewkDefaultFetch,
            code,
          ).timeout(const Duration(seconds: 12));
          if (info.cover.isNotEmpty) {
            merged = {...merged, code.toUpperCase(): info.cover};
            if (mounted) setState(() => _covers = merged);
          }
        } catch (_) {}
      }
    }

    await Future.wait([for (var i = 0; i < 4; i++) worker()]);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('annual2026_covers_v2', jsonEncode(merged));
    } catch (_) {}
  }

  List<String> get _allActressNames => {
    for (final section in annual2026ActressSections) ...section.names,
    for (final c in annual2026Champions)
      if (!RegExp(r'^[A-Z]').hasMatch(c.value)) c.value,
  }.toList();

  /// 女优在线补：覆盖层先上屏，库内没人或没头像的逐个去
  /// JavDB 网站按名补 id/头像，补到落盘下次秒显。
  Future<void> _loadOnlineActors() async {
    // 测试注入封面表时不真联网补（注入 actorSearch 才跑）。
    if (widget.coverLoader != null && widget.actorSearch == null) return;
    var actors = <String, JavdbActor>{};
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('annual2026_online_actors_v1') ?? '';
      if (raw.isNotEmpty) {
        for (final e in (jsonDecode(raw) as Map).entries) {
          final row = e.value as Map;
          actors[e.key.toString()] = JavdbActor(
            id: (row['id'] ?? '').toString(),
            name: e.key.toString(),
            avatarUrl: (row['avatar'] ?? '').toString(),
          );
        }
      }
    } catch (_) {}
    if (mounted && actors.isNotEmpty) {
      setState(() => _onlineActors = actors);
    }
    final missing = [
      for (final name in _allActressNames)
        if (!actors.containsKey(name) &&
            (_matchPerson(name)?.avatarUrl ?? '').isEmpty)
          name,
    ];
    var cursor = 0;
    Future<void> worker() async {
      while (cursor < missing.length && mounted) {
        final name = missing[cursor++];
        final actor = await _searchActor(name);
        if (actor != null) {
          actors = {...actors, name: actor};
          if (mounted) setState(() => _onlineActors = actors);
        }
      }
    }

    await Future.wait([for (var i = 0; i < 4; i++) worker()]);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'annual2026_online_actors_v1',
        jsonEncode({
          for (final e in actors.entries)
            e.key: {'id': e.value.id, 'avatar': e.value.avatarUrl},
        }),
      );
    } catch (_) {}
  }

  Future<JavdbActor?> _searchActor(String name) async {
    try {
      return await (widget.actorSearch ?? _javdb.searchActorByNameWeb)(name)
          .timeout(const Duration(seconds: 15));
    } catch (_) {
      return null;
    }
  }

  /// 点女优：库内有人走库内下钻；库内没有去 JavDB 补到
  /// 演员后进在线女优页（作品网格），不再报「库内暂无」。
  Future<void> _openActress(BuildContext context, String name) async {
    final person = _matchPerson(name);
    if (person != null) {
      onOpenPerson(person);
      return;
    }
    var actor = _onlineActors[name];
    if (actor == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('正在去 JavDB 补 $name…')));
      actor = await _searchActor(name);
      if (actor != null && mounted) {
        setState(() => _onlineActors = {..._onlineActors, name: actor!});
      }
    }
    if (!context.mounted) return;
    if (actor == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('JavDB 暂时没补到 $name，稍后再试')));
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        settings: const RouteSettings(name: 'detail'),
        builder: (_) =>
            JavdbActorPage(actor: actor!, repository: repository),
      ),
    );
  }

  /// 卡片图：真封面/头像（2026-12-31 用户截图令修复番号影片
  /// 封面和女优头像）。定根：旧实现走 Image.network，JavDB
  /// 图床封面字节带 XOR 加密普通网络图解不出必失败回占位，
  /// 且作品行根本没挂图只画番号文本。改走 ActressAvatarImage
  /// 字节通道（取字节→解密判定→魔数校验，瞬时失败同地址
  /// 重试、成功记账缓存），封面/头像同一条真图链；加载中与
  /// 全失败回带字占位不空卡。
  Widget _cardImage(String url, String fallback, {double radius = 10}) {
    Widget placeholder() => ColoredBox(
      color: AvStyle.fieldFill,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.movie_outlined, color: AvStyle.dim, size: 22),
              const SizedBox(height: 4),
              Text(
                fallback,
                maxLines: 2,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: AvStyle.dim,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: url.trim().isEmpty
          ? placeholder()
          : ActressAvatarImage(
              name: fallback,
              candidates: [url],
              lookup: false,
              placeholder: placeholder(),
            ),
    );
  }

  /// 女优头像：走按名解析链（库内地址→JavDB/潮流同名追加，
  /// 字节解密+重试+成功账），五冠王与女优格共用，不再只认
  /// 库内单地址 Image.network（加密图床必空）。
  Widget _actressImage(String name, {double radius = 10}) {
    final person = _matchPerson(name);
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: ActressAvatarImage(
        name: name,
        candidates: [
          person?.avatarUrl ?? '',
          _onlineActors[name]?.avatarUrl ?? '',
        ],
        placeholder: ColoredBox(
          color: AvStyle.fieldFill,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.face_retouching_natural_outlined,
                    color: AvStyle.dim,
                    size: 22,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    name,
                    maxLines: 2,
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: AvStyle.dim,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  ActressPerson? _matchPerson(String name) {
    final key = actressNameKey(name);
    for (final person in persons) {
      if (actressNameKey(person.displayName) == key) return person;
      for (final alias in person.aliases) {
        if (actressNameKey(alias) == key) return person;
      }
    }
    return null;
  }

  void _openWork(BuildContext context, String code) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        settings: const RouteSettings(name: 'detail'),
        builder: (_) => ActressWorkDetailPage.byCode(
          code: code,
          title: code,
          poster: annualCoverFor(_covers, code),
          fallback: ActressLibraryDbFallback.shared,
          repository: repository,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: const ValueKey('annual2026-list'),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
      children: [
        _hero(),
        _sectionTitle('五冠王'),
        _champions(context),
        for (final section in annual2026WorkSections) ...[
          _sectionTitle(section.title),
          _workRow(context, section.codes),
        ],
        for (final section in annual2026ActressSections) ...[
          _sectionTitle(section.title),
          _actressGrid(context, section.names),
        ],
        _sectionTitle('厂牌 TOP10'),
        _rankList(annual2026Makers, maker: true),
        _sectionTitle('番号前缀 TOP10'),
        _rankList(annual2026Prefixes),
        _sectionTitle('每月冠军'),
        _monthly(context),
      ],
    );
  }

  Widget _hero() {
    Widget stat(String label, int value) => Expanded(
      child: Column(
        children: [
          Text(
            '$value',
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w800,
              color: AvStyle.text,
            ),
          ),
          Text(label, style: TextStyle(fontSize: 12, color: AvStyle.dim)),
        ],
      ),
    );
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AvStyle.fieldFill,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AvStyle.border),
      ),
      child: Column(
        children: [
          Text(
            '2026 年度盘点',
            style: TextStyle(
              fontSize: 24,
              fontWeight: FontWeight.w800,
              color: AvStyle.text,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '数据截至 2026-12-23',
            style: TextStyle(fontSize: 12, color: AvStyle.dim),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              stat('2026 新片', annual2026Overview.newFilms),
              stat('活跃演员', annual2026Overview.actresses),
              stat('活跃厂牌', annual2026Overview.makers),
            ],
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(String title) => Padding(
    padding: const EdgeInsets.fromLTRB(2, 20, 2, 10),
    child: Text(
      title,
      key: ValueKey('annual2026-section-$title'),
      style: TextStyle(
        fontSize: 17,
        fontWeight: FontWeight.w800,
        color: AvStyle.text,
      ),
    ),
  );

  Widget _rankBadge(int rank) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    decoration: BoxDecoration(
      color: annualRankColor(rank),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Text(
      '$rank',
      style: TextStyle(
        color: rank <= 3 ? Colors.black : Colors.white,
        fontWeight: FontWeight.w700,
        fontSize: 12,
      ),
    ),
  );

  Widget _champions(BuildContext context) {
    return SizedBox(
      height: 116,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: annual2026Champions.length,
        separatorBuilder: (_, _) => const SizedBox(width: 10),
        itemBuilder: (context, i) {
          final c = annual2026Champions[i];
          final isWork = RegExp(r'^[A-Z]').hasMatch(c.value);
          return InkWell(
            key: ValueKey('annual2026-champion-$i'),
            borderRadius: BorderRadius.circular(12),
            onTap: () {
              if (isWork) {
                _openWork(context, c.value);
              } else {
                unawaited(_openActress(context, c.value));
              }
            },
            child: Container(
              width: 196,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: AvStyle.fieldFill,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFD4A017)),
              ),
              child: Row(
                children: [
                  SizedBox(
                    width: 72,
                    height: 88,
                    child: isWork
                        ? _cardImage(
                            annualCoverFor(_covers, c.value),
                            c.value,
                            radius: 8,
                          )
                        : _actressImage(c.value, radius: 8),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          c.label,
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFFD4A017),
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          c.value,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                            color: AvStyle.text,
                          ),
                        ),
                        if (c.sub.isNotEmpty)
                          Text(
                            c.sub,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: AvStyle.dim),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _workRow(BuildContext context, List<String> codes) {
    return SizedBox(
      height: 156,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: codes.length,
        separatorBuilder: (_, _) => const SizedBox(width: 10),
        itemBuilder: (context, i) {
          final code = codes[i];
          return InkWell(
            key: ValueKey('annual2026-work-$code-$i'),
            borderRadius: BorderRadius.circular(10),
            onTap: () => _openWork(context, code),
            child: SizedBox(
              width: 136,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Stack(
                    children: [
                      SizedBox(
                        height: 108,
                        width: 136,
                        child: _cardImage(annualCoverFor(_covers, code), code),
                      ),
                      Positioned(left: 6, top: 6, child: _rankBadge(i + 1)),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    code,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: AvStyle.text,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _actressGrid(BuildContext context, List<String> names) {
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 4,
        crossAxisSpacing: 10,
        mainAxisSpacing: 12,
        childAspectRatio: 0.78,
      ),
      itemCount: names.length,
      itemBuilder: (context, i) {
        final name = names[i];
        return InkWell(
          key: ValueKey('annual2026-actress-$name-$i'),
          borderRadius: BorderRadius.circular(10),
          onTap: () => unawaited(_openActress(context, name)),
          child: Column(
            children: [
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _actressImage(name),
                    Positioned(left: 5, top: 5, child: _rankBadge(i + 1)),
                  ],
                ),
              ),
              const SizedBox(height: 5),
              Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: AvStyle.text,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _rankList(List<String> names, {bool maker = false}) {
    return Column(
      children: [
        for (var i = 0; i < names.length; i++)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 2),
            child: Row(
              children: [
                _rankBadge(i + 1),
                const SizedBox(width: 12),
                SizedBox(
                  width: 64,
                  height: 44,
                  child: _cardImage(
                    _prefixCovers[maker
                            ? (annual2026MakerPrefixes[names[i]] ?? '')
                            : names[i]] ??
                        '',
                    names[i],
                    radius: 6,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    names[i],
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: AvStyle.text,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _monthly(BuildContext context) {
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 10,
        mainAxisSpacing: 10,
        childAspectRatio: 0.92,
      ),
      itemCount: annual2026MonthlyChampions.length,
      itemBuilder: (context, i) {
        final code = annual2026MonthlyChampions[i];
        return InkWell(
          key: ValueKey('annual2026-month-${i + 1}'),
          borderRadius: BorderRadius.circular(10),
          onTap: () => _openWork(context, code),
          child: Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: AvStyle.fieldFill,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AvStyle.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _cardImage(annualCoverFor(_covers, code), code),
                ),
                const SizedBox(height: 6),
                Text(
                  '${i + 1}月冠军',
                  style: TextStyle(fontSize: 12, color: AvStyle.dim),
                ),
                const SizedBox(height: 4),
                Text(
                  code,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.w800,
                    color: AvStyle.text,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
