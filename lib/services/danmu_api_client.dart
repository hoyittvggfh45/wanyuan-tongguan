// danmu-api 服务消费端（MuseTV 市场条目，2026-12-24
// 审计：服务能起页能开，壳无弹幕接口消费端）：市场装完
// 写 prefs danmu_api_url=http://127.0.0.1:9321，播放页
// 按标题走弹弹play 兼容接口 search→bangumi→comment
// XML，解析后并进外部弹幕时间轴。best-effort：服务没装/
// 没起/匹配不到回空，不挡播放、不假报。
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/playlet_comment.dart';
import 'danmaku_xml.dart';
import 'ds_server_plugin.dart';

class DanmuApiClient {
  DanmuApiClient._();

  static Future<List<PlayletComment>> fetchForTitle({
    required String title,
    required int episodeIndex,
  }) async {
    final keyword = title.trim();
    if (keyword.isEmpty) return const [];
    try {
      // 先拉起再读地址：服务没在跑且原口被占时 ensureRunning
      // 会自动换口并同步 prefs，先读旧址本次请求打旧口。
      await DsServerPluginStore.instance.ensureRunning('danmu-api');
      final prefs = await SharedPreferences.getInstance();
      final base = (prefs.getString('danmu_api_url') ?? '').trim();
      if (base.isEmpty) return const [];
      final search = await _getJson(
        '$base/api/v2/search/anime?keyword=${Uri.encodeQueryComponent(keyword)}',
      );
      final animes = search?['animes'];
      if (animes is! List || animes.isEmpty) return const [];
      final first = animes.first;
      if (first is! Map) return const [];
      final animeId = first['animeId'];
      if (animeId == null) return const [];
      final bangumi = await _getJson('$base/api/v2/bangumi/$animeId');
      final episodes = (bangumi?['bangumi'] as Map?)?['episodes'];
      if (episodes is! List || episodes.isEmpty) return const [];
      final index = episodeIndex.clamp(0, episodes.length - 1);
      final episode = episodes[index];
      if (episode is! Map) return const [];
      final episodeId = episode['episodeId'];
      if (episodeId == null) return const [];
      final response = await http
          .get(
            Uri.parse(
              '$base/api/v2/comment/$episodeId?withRelated=true&format=xml',
            ),
          )
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) return const [];
      return parseDanmakuXml(utf8.decode(response.bodyBytes));
    } catch (_) {
      return const [];
    }
  }

  static Future<Map<String, dynamic>?> _getJson(String url) async {
    final response = await http
        .get(Uri.parse(url))
        .timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) return null;
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
  }
}
