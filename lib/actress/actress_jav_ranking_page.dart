import 'package:flutter/material.dart';

import '../services/actress_fav_store.dart';
import '../services/app_theme.dart' show onColorFor;
import '../services/follow_store.dart';
import '../services/library_store.dart';
import '../services/shelf_store.dart';
import 'actress_adapter_repository.dart';
import 'actress_adapter_store.dart';
import 'actress_av_style.dart';
import 'actress_database.dart';
import 'actress_detail_page.dart';
import 'actress_json_fallback.dart';
import 'daily_ranking.dart';
import 'actress_film_ranking_page.dart';
import 'actress_models.dart';
import 'actress_work_detail_page.dart';
import 'actress_library_db.dart';
import 'watch_rank.dart';

/// 日本女优榜单（2026-12-20 用户录屏令「我也要建一个这样的」）：
/// 搜索女优/番号/标题 + 八页签（女优榜/作品榜/我的收藏/我的关注/
/// 我的爱看/我的播放列表/推荐/数据画像）。数据全接现行在线女优库
/// 与壳内收藏/关注/历史/书架，点卡站内详情、播放走库内真实线路，
/// 不跳外站、不编造热度。点女优卡页内下钻（2026-12-20 用户令
/// 「女优榜单能不能别跳转页面」、2026-12-21 再令「点击榜单
/// 不要跳转页面」）：顶部搜索与八页签不变，原榜单保活不丢
/// 滚动，下方只换该女优作品网格（不塞整页女优详情），
/// 面包屑/系统返回先退回榜单。榜单前
/// 1000 人（同日令「榜单前1000部」），每日随机候选池 3000 人。
/// 2026-12-21 用户令 app 排行榜按用户播放浏览量排：女优榜/
/// 作品榜拉服务端全用户聚合（真出画计播放、进详情计浏览）
/// 按合计倒序，有量者在前显次数；拉不到/没数据回退每日随机。
/// 榜单展示上限（女优榜前 1000 人、作品榜前 1000 部）。
const javRankingLimit = 1000;

/// 每日随机候选池（人气前 3000 人里当日抽换前 1000）。
const javRankingPoolLimit = 3000;

const javRankingTabs = [
  '女优榜',
  '作品榜',
  '我的收藏',
  '我的关注',
  '我的爱看',
  '我的播放列表',
  '推荐',
  '数据画像',
];

/// 女优榜前 [limit]（纯函数）：按现行库人气分排序（作品数/名次），
/// 剔占位名与男优，简繁同名只出一张（取作品多者）。
List<ActressPerson> buildActressTop100(
  List<ActressPerson> persons, {
  int limit = javRankingLimit,
}) {
  final byKey = <String, ActressPerson>{};
  for (final person in persons) {
    final name = person.displayName.trim();
    if (name.isEmpty || actressPseudoNames.contains(name)) continue;
    if (person.sex.contains('男')) continue;
    final key = actressNameKey(name);
    final old = byKey[key];
    if (old == null || person.displayWorks > old.displayWorks) {
      byKey[key] = person;
    }
  }
  final sorted = byKey.values.toList()..sort(compareActressRank);
  return sorted.take(limit).toList();
}

/// 推荐（纯函数）：未收藏未关注的人，recommended 优先，
/// 组内按日期种子每日随机（同日稳定、次日换序换人）。
List<ActressPerson> buildActressRecommend(
  List<ActressPerson> ranked, {
  required Set<String> excludeNameKeys,
  int limit = javRankingLimit,
  DateTime? day,
}) {
  final pool = ranked
      .where((p) => !excludeNameKeys.contains(actressNameKey(p.displayName)))
      .toList();
  final shuffled = dailyShuffled(
    pool,
    keyOf: (p) => actressNameKey(p.displayName),
    salt: 'recommend',
    day: day,
  );
  // recommended 组在前、组内保持当日随机序（不用不稳定排序）。
  final ordered = [
    ...shuffled.where((p) => p.recommended),
    ...shuffled.where((p) => !p.recommended),
  ];
  return ordered.take(limit).toList();
}

/// 女优榜当日榜（纯函数）：人气候选池按日期种子每日随机抽换，
/// 取前 [limit] 名，名次即当日顺序（同日稳定、次日更换）。
List<ActressPerson> buildActressDailyTop(
  List<ActressPerson> pool, {
  int limit = javRankingLimit,
  DateTime? day,
}) {
  return dailyShuffled(
    pool,
    keyOf: (p) => actressNameKey(p.displayName),
    salt: 'actress',
    day: day,
  ).take(limit).toList();
}

/// 数据画像统计（纯函数）：只数壳内真实数据。
({
  int favs,
  int follows,
  int history,
  int shelf,
  String topAuthor,
  int topAuthorCount,
})
javProfileStats({
  required int favs,
  required int follows,
  required List<Map<String, dynamic>> history,
  required int shelf,
}) {
  final byAuthor = <String, int>{};
  for (final entry in history) {
    final author = '${entry['author'] ?? ''}'.trim();
    if (author.isEmpty) continue;
    for (final name in author.split(RegExp(r'[/、,，]'))) {
      final clean = name.trim();
      if (clean.isEmpty) continue;
      byAuthor[clean] = (byAuthor[clean] ?? 0) + 1;
    }
  }
  var topAuthor = '';
  var topCount = 0;
  byAuthor.forEach((name, count) {
    if (count > topCount) {
      topAuthor = name;
      topCount = count;
    }
  });
  return (
    favs: favs,
    follows: follows,
    history: history.length,
    shelf: shelf,
    topAuthor: topAuthor,
    topAuthorCount: topCount,
  );
}

class JavRankingPage extends StatefulWidget {
  const JavRankingPage({
    super.key,
    required this.repository,
    required this.store,
    required this.database,
    this.personsLoader,
    this.today,
    this.detailFallback,
    this.watchRankLoader,
    this.embedded = false,
  });

  final AppRepository repository;
  final LocalStore store;
  final ActressDatabase database;

  /// 测试注入：榜单取数；不传读现行女优库。
  final Future<List<ActressPerson>> Function()? personsLoader;

  /// 测试注入：当日日期（每日随机种子）；不传用本地今天。
  final DateTime? today;

  /// 测试注入：页内下钻详情的兜底；不传详情页自建。
  @visibleForTesting
  final ActressJsonFallback? detailFallback;

  /// 测试注入：播放浏览聚合榜取数；不传拉服务端聚合。
  final Future<WatchRankData> Function()? watchRankLoader;

  /// 内嵌演员库当前页时不套 Scaffold/AppBar（2026-12-21
  /// 用户令点击榜单不跳转页面）：演员库顶部搜索与入口行
  /// 常驻，下方只换榜单内容。
  final bool embedded;

  @override
  State<JavRankingPage> createState() => _JavRankingPageState();
}

class _JavRankingPageState extends State<JavRankingPage> {
  var _tab = 0;
  var _loading = true;
  var _persons = <ActressPerson>[];
  var _watchRank = WatchRankData();
  final _search = TextEditingController();

  /// 页内下钻栈（点女优卡不跳页）：栈顶作品占下方内容区，
  /// 顶部搜索与页签常驻不变，面包屑/系统返回逐级退回榜单。
  final _drill = <ActressPerson>[];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    var persons = <ActressPerson>[];
    var watchRank = WatchRankData();
    try {
      persons =
          await (widget.personsLoader?.call() ??
              widget.database.allPersonsForRanking(sex: ActressSexFilter.all));
    } catch (_) {
      persons = [];
    }
    try {
      watchRank =
          await (widget.watchRankLoader?.call() ?? fetchWatchRankData());
    } catch (_) {
      watchRank = WatchRankData();
    }
    if (!mounted) return;
    // 候选池人气前 3000；池外但真有播放浏览量的女优也进池，
    // 不让真实热度被作品数池挡在榜外。
    final rankedAll = buildActressTop100(persons, limit: persons.length);
    final pool = rankedAll.take(javRankingPoolLimit).toList();
    if (watchRank.actressTotalByNameKey.isNotEmpty) {
      pool.addAll(
        rankedAll
            .skip(javRankingPoolLimit)
            .where((p) => watchRank.actressTotal(p.displayName) > 0),
      );
    }
    setState(() {
      _persons = pool;
      _watchRank = watchRank;
      _loading = false;
    });
  }

  /// 榜单序：有播放浏览聚合时按合计倒序（同量/无量保持每日
  /// 随机序），没数据就是每日随机序（同日稳定、次日更换）。
  List<ActressPerson> get _dailyPool => sortActressesByWatchRank(
    dailyShuffled(
      _persons,
      keyOf: (p) => actressNameKey(p.displayName),
      salt: 'actress',
      day: widget.today,
    ),
    _watchRank,
  );

  List<ActressPerson> get _filtered {
    final query = _search.text.trim().toLowerCase();
    if (query.isEmpty) return _dailyPool;
    return _dailyPool
        .where(
          (p) =>
              p.displayName.toLowerCase().contains(query) ||
              p.aliases.any((a) => a.toLowerCase().contains(query)),
        )
        .toList();
  }

  void _openPerson(ActressPerson person) {
    if (person.localId == 0) return;
    if (_drill.isNotEmpty && _drill.last.localId == person.localId) return;
    setState(() => _drill.add(person));
  }

  void _closeDrill() {
    if (_drill.isEmpty) return;
    setState(() => _drill.removeLast());
  }

  void _openByName(String name, int localId) {
    final hit = _persons.where(
      (p) => actressNameKey(p.displayName) == actressNameKey(name),
    );
    if (hit.isNotEmpty) {
      _openPerson(hit.first);
    } else if (localId != 0) {
      _openPerson(ActressPerson(localId: localId, displayName: name));
    }
  }

  void _submitSearch(String value) {
    final query = value.trim();
    if (query.isEmpty) return;
    // 番号形态直接进作品详情（站内按番号匹配库内播放线路）。
    if (RegExp(r'^[A-Za-z]{2,10}[-_ ]?\d{2,6}$').hasMatch(query)) {
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          settings: const RouteSettings(name: 'detail'),
          builder: (_) => ActressWorkDetailPage.byCode(
            code: query.toUpperCase(),
            title: query.toUpperCase(),
            poster: '',
            fallback: ActressLibraryDbFallback.shared,
            repository: widget.repository,
          ),
        ),
      );
      return;
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final content = Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: TextField(
            key: const ValueKey('jav-ranking-search'),
            controller: _search,
            style: TextStyle(color: AvStyle.text),
            onChanged: (_) => setState(() {}),
            onSubmitted: _submitSearch,
            decoration: InputDecoration(
              hintText: '搜索女优 / 番号 / 标题',
              hintStyle: TextStyle(color: AvStyle.dim),
              prefixIcon: Icon(Icons.search, color: AvStyle.dim),
              isDense: true,
              // 搜索栏底与字成对（2026-12-25 群反馈女优榜单
              // 里面栏白底白字）：不靠主题默认填充，浅色外观
              // 下主题卡面/填充是白的、正文却是深紫页的白字。
              filled: true,
              fillColor: AvStyle.fieldFill,
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(24),
                borderSide: BorderSide(color: AvStyle.border),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(24),
                borderSide: BorderSide(color: AvStyle.accent),
              ),
            ),
          ),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Row(
            children: [
              for (var i = 0; i < javRankingTabs.length; i++)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    key: ValueKey('jav-ranking-tab-$i'),
                    // 页签栏底与字成对（同上群反馈）：未选深底
                    // 正文色、选中强调底配 onColorFor 对比字，
                    // 不吃主题默认（浅色外观白底配白字看不清）。
                    backgroundColor: AvStyle.bg,
                    selectedColor: AvStyle.accent,
                    checkmarkColor: onColorFor(AvStyle.accent),
                    side: BorderSide(color: AvStyle.border),
                    label: Text(
                      javRankingTabs[i],
                      style: TextStyle(
                        color: _tab == i
                            ? onColorFor(AvStyle.accent)
                            : AvStyle.text,
                        fontWeight: _tab == i
                            ? FontWeight.w700
                            : FontWeight.w400,
                      ),
                    ),
                    selected: _tab == i,
                    onSelected: (_) => setState(() {
                      _tab = i;
                      _drill.clear();
                    }),
                  ),
                ),
            ],
          ),
        ),
        if (_drill.isNotEmpty) _breadcrumb(),
        Expanded(child: _body()),
      ],
    );
    return PopScope(
      canPop: _drill.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _closeDrill();
      },
      child: widget.embedded
          ? content
          : Scaffold(
              appBar: AppBar(title: const Text('日本女优榜单')),
              body: content,
            ),
    );
  }

  /// 面包屑：榜单页签 > 当前女优，点返回退一级回榜单，
  /// 顶部搜索与页签全程不变（照 folder 页内下钻口径）。
  Widget _breadcrumb() {
    final person = _drill.last;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 2),
      child: Row(
        children: [
          IconButton(
            key: const ValueKey('jav-ranking-drill-back'),
            tooltip: '返回榜单',
            icon: const Icon(Icons.arrow_back_rounded),
            onPressed: _closeDrill,
          ),
          Expanded(
            child: Text(
              '${javRankingTabs[_tab]} > ${person.displayName}',
              key: const ValueKey('jav-ranking-breadcrumb'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: AvStyle.text,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _body() {
    // 页内下钻不跳页（2026-12-21 用户再令）：原榜单网格
    // Offstage 保活（状态与滚动位置不丢），上方只覆盖该
    // 女优作品网格；顶部搜索、八页签与面包屑全程不变。
    // 不再把整页女优详情塞进下方，避免看起来像跳新页面。
    return Stack(
      fit: StackFit.expand,
      children: [
        TickerMode(
          enabled: _drill.isEmpty,
          child: Offstage(offstage: _drill.isNotEmpty, child: _tabBody()),
        ),
        if (_drill.isNotEmpty)
          ActressDetailPage(
            key: ValueKey('jav-ranking-drill-${_drill.last.localId}'),
            localId: _drill.last.localId,
            repository: widget.repository,
            store: widget.store,
            database: widget.database,
            fallback: widget.detailFallback,
            embedded: true,
            worksOnly: true,
            onClose: _closeDrill,
          ),
      ],
    );
  }

  Widget _tabBody() {
    if (_loading && _tab != 1) {
      return const Center(child: CircularProgressIndicator());
    }
    switch (_tab) {
      case 1:
        return FilmRankingPage(
          repository: widget.repository,
          store: widget.store,
          database: widget.database,
          embedded: true,
          today: widget.today,
          watchRankLoader: widget.watchRankLoader,
        );
      case 2:
        return _favTab();
      case 3:
        return _followTab();
      case 4:
        return _historyTab(playlist: false);
      case 5:
        return _historyTab(playlist: true);
      case 6:
        return _personGrid(
          buildActressRecommend(
            _filtered,
            day: widget.today,
            excludeNameKeys: {
              for (final fav in ActressFavStore.instance.records())
                actressNameKey(fav.name),
              for (final target in FollowStore.instance.records())
                actressNameKey(target.displayName),
            },
          ),
          emptyText: '暂无推荐（先导入女优库）',
        );
      case 7:
        return _profileTab();
      default:
        final grid = _personGrid(
          _filtered.take(javRankingLimit).toList(),
          emptyText: '暂无女优榜数据（先导入数据库）',
          ranked: true,
        );
        if (_watchRank.actressTotalByNameKey.isEmpty) return grid;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
              child: Text(
                '按用户播放浏览量排',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: AvStyle.text,
                ),
              ),
            ),
            Expanded(child: grid),
          ],
        );
    }
  }

  Widget _personGrid(
    List<ActressPerson> persons, {
    required String emptyText,
    bool ranked = false,
  }) {
    if (persons.isEmpty) {
      return Center(
        child: Text(emptyText, style: TextStyle(color: AvStyle.dim)),
      );
    }
    return GridView.builder(
      key: const ValueKey('jav-ranking-persons'),
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 10,
        mainAxisSpacing: 14,
        childAspectRatio: 0.72,
      ),
      itemCount: persons.length,
      itemBuilder: (context, index) {
        final person = persons[index];
        return InkWell(
          key: ValueKey('jav-rank-person-$index'),
          borderRadius: BorderRadius.circular(10),
          onTap: () => _openPerson(person),
          child: Column(
            children: [
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: person.avatarUrl.isEmpty
                          ? ColoredBox(
                              color: AvStyle.fieldFill,
                              child: Center(
                                child: Text(
                                  person.displayName.characters.first,
                                  style: TextStyle(
                                    fontSize: 28,
                                    color: AvStyle.text,
                                  ),
                                ),
                              ),
                            )
                          : Image.network(
                              person.avatarUrl,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) =>
                                  ColoredBox(color: AvStyle.fieldFill),
                            ),
                    ),
                    if (ranked)
                      Positioned(
                        left: 6,
                        top: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: index < 3
                                ? const Color(0xFFD4A017)
                                : const Color(0x99000000),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            '${index + 1}',
                            style: TextStyle(
                              // 前三金底白字对比只有 2.4:1，
                              // 改深字（8.8:1）；其余黑底白字。
                              color: index < 3 ? Colors.black : Colors.white,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              Text(
                person.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                // 深紫底上名字走演员库正文字色，不用主题深色字
                // （2026-12-21 用户截图女优名字字体看不见）。
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: AvStyle.text,
                ),
              ),
              Text(
                ranked && _watchRank.actressTotal(person.displayName) > 0
                    ? '播放浏览 ${_watchRank.actressTotal(person.displayName)} 次'
                          ' · 约 ${person.displayWorks} 部'
                    : '约 ${person.displayWorks} 部',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: AvStyle.dim),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _favTab() {
    final favs = ActressFavStore.instance
        .records()
        .take(javRankingLimit)
        .toList();
    final shelf = ShelfStore.instance
        .records()
        .where((r) => r.item.kind == 'film' || r.item.kind == 'video')
        .take(javRankingLimit)
        .toList();
    if (favs.isEmpty && shelf.isEmpty) {
      return Center(
        child: Text(
          '暂无收藏（女优详情点星标、作品点追剧）',
          style: TextStyle(color: AvStyle.dim),
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        for (final fav in favs)
          ListTile(
            leading: CircleAvatar(
              backgroundColor: AvStyle.fieldFill,
              foregroundColor: AvStyle.text,
              backgroundImage: fav.avatarUrl.isEmpty
                  ? null
                  : NetworkImage(fav.avatarUrl),
              child: fav.avatarUrl.isEmpty
                  ? Text(fav.name.characters.first)
                  : null,
            ),
            title: Text(fav.name, style: TextStyle(color: AvStyle.text)),
            subtitle: Text(
              '约 ${fav.worksCount} 部',
              style: TextStyle(color: AvStyle.dim),
            ),
            onTap: () => _openByName(fav.name, fav.localId),
          ),
        for (final record in shelf)
          ListTile(
            leading: Icon(Icons.movie_outlined, color: AvStyle.dim),
            title: Text(
              record.item.title,
              style: TextStyle(color: AvStyle.text),
            ),
            subtitle: Text(
              record.item.author,
              style: TextStyle(color: AvStyle.dim),
            ),
          ),
      ],
    );
  }

  Widget _followTab() {
    final targets = FollowStore.instance
        .records()
        .take(javRankingLimit)
        .toList();
    if (targets.isEmpty) {
      return Center(
        child: Text('暂无关注（女优详情关注后在这里）', style: TextStyle(color: AvStyle.dim)),
      );
    }
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        for (final target in targets)
          ListTile(
            leading: Icon(Icons.person_outline, color: AvStyle.dim),
            title: Text(
              target.displayName,
              style: TextStyle(color: AvStyle.text),
            ),
            subtitle: Text(
              target.unreadCount > 0 ? '新增 ${target.unreadCount} 部未读' : '已关注',
              style: TextStyle(color: AvStyle.dim),
            ),
            onTap: () => _openByName(target.displayName, 0),
          ),
      ],
    );
  }

  Widget _historyTab({required bool playlist}) {
    final history = LibraryStore.instance
        .historySnapshot()
        .where((e) => e['kind'] == 'film' || e['kind'] == 'video' || playlist)
        .toList();
    final shelf = ShelfStore.instance.records();
    final items =
        (playlist
                ? [
                    for (final r in shelf)
                      {'title': r.item.title, 'author': r.item.author},
                    ...history,
                  ]
                : history)
            .take(javRankingLimit)
            .toList();
    if (items.isEmpty) {
      return Center(child: Text(playlist ? '播放列表为空' : '暂无爱看记录'));
    }
    return ListView.builder(
      padding: const EdgeInsets.all(12),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final entry = items[index];
        return ListTile(
          leading: Icon(
            playlist ? Icons.playlist_play : Icons.favorite_border,
            color: AvStyle.dim,
          ),
          title: Text(
            '${entry['title'] ?? ''}',
            style: TextStyle(color: AvStyle.text),
          ),
          subtitle: Text(
            '${entry['author'] ?? ''}',
            style: TextStyle(color: AvStyle.dim),
          ),
        );
      },
    );
  }

  Widget _profileTab() {
    final stats = javProfileStats(
      favs: ActressFavStore.instance.records().length,
      follows: FollowStore.instance.records().length,
      history: LibraryStore.instance.historySnapshot(),
      shelf: ShelfStore.instance.records().length,
    );
    final totalWorks = _persons.fold<int>(0, (sum, p) => sum + p.displayWorks);
    Widget card(String label, String value) => Card(
      // 画像卡底与字成对（2026-12-25 群反馈白底白字定根：
      // 浅色外观主题 cardTheme 是白卡、深紫页正文是白字，
      // MoyiPageBackground 的 copyWith 没盖 cardTheme）。
      color: AvStyle.fieldFill,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: AvStyle.border),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Text(
              value,
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w700,
                color: AvStyle.text,
              ),
            ),
            const SizedBox(height: 4),
            Text(label, style: TextStyle(color: AvStyle.warm)),
          ],
        ),
      ),
    );
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        GridView.count(
          crossAxisCount: 2,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          childAspectRatio: 1.6,
          children: [
            card('收藏女优', '${stats.favs}'),
            card('关注', '${stats.follows}'),
            card('观看历史', '${stats.history}'),
            card('书架/播放列表', '${stats.shelf}'),
            card('榜单女优', '${_persons.length}'),
            card('榜单作品合计', '$totalWorks'),
          ],
        ),
        if (stats.topAuthor.isNotEmpty)
          ListTile(
            leading: Icon(Icons.insights_outlined, color: AvStyle.dim),
            title: Text(
              '最爱看：${stats.topAuthor}',
              style: TextStyle(color: AvStyle.text),
            ),
            subtitle: Text(
              '历史里出现 ${stats.topAuthorCount} 次',
              style: TextStyle(color: AvStyle.dim),
            ),
          ),
      ],
    );
  }
}
