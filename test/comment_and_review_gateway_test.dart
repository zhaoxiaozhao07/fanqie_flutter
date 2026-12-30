import 'dart:convert';
import 'dart:io';

import 'package:fanqie_flutter/models/book.dart';
import 'package:fanqie_flutter/models/chapter.dart';
import 'package:fanqie_flutter/models/comment.dart';
import 'package:fanqie_flutter/screens/reader_screen.dart';
import 'package:fanqie_flutter/services/api_service.dart';
import 'package:fanqie_flutter/services/fanqie_backend_engine.dart';
import 'package:fanqie_flutter/services/fanqie_mobile_gateway.dart';
import 'package:fanqie_flutter/services/reader_cache_service.dart';
import 'package:fanqie_flutter/widgets/paragraph_comment_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Headers extends Fake implements HttpHeaders {
  final values = <String, Object>{};
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) =>
      values[name.toLowerCase()] = value;
}

class _Response extends Fake implements HttpClientResponse {
  final Object value;
  @override
  final int statusCode;
  _Response(this.value, {this.statusCode = 200});
  @override
  Future<T> fold<T>(T initial, T Function(T, List<int>) combine) async =>
      combine(initial, utf8.encode(jsonEncode(value)));
}

class _Request extends Fake implements HttpClientRequest {
  @override
  final Uri uri;
  final bool isPost;
  final Future<HttpClientResponse> Function(_Request) respond;
  final bytes = <int>[];
  @override
  final _Headers headers = _Headers();
  _Request(this.uri, this.isPost, this.respond);
  Map<String, dynamic> get body => bytes.isEmpty
      ? const {}
      : jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  @override
  void add(List<int> data) => bytes.addAll(data);
  @override
  Future<HttpClientResponse> close() => respond(this);
}

class _MockHttpClient extends Fake implements HttpClient {
  final Future<HttpClientResponse> Function(_Request) respond;
  final requests = <_Request>[];
  _MockHttpClient(this.respond);

  @override
  Future<HttpClientRequest> getUrl(Uri uri) async {
    final request = _Request(uri, false, respond);
    requests.add(request);
    return request;
  }

  @override
  Future<HttpClientRequest> postUrl(Uri uri) async {
    final request = _Request(uri, true, respond);
    requests.add(request);
    return request;
  }
}

class _BookReviewSheetApi extends ApiService {
  final List<({String commentId, String bookId, String cursor})>
  reviewReplyCalls = [];
  final List<({int sort, String cursor})> reviewListCalls = [];

  @override
  Future<CommentPageData?> getBookReviews(
    String bookId, {
    int sort = 1,
    String cursor = '',
    int count = 20,
  }) async {
    reviewListCalls.add((sort: sort, cursor: cursor));
    return CommentPageData(
      total: 2,
      hasMore: false,
      cursor: '2',
      comments: [
        CommentItem(
          id: 'rev-1',
          bookId: bookId,
          chapterId: '',
          userName: '资深读者',
          text: sort == 3 ? '最新书评内容' : '热门书评内容',
          score: 10,
          diggCount: 99,
          replyCount: 2,
          createTime: 1798500000,
        ),
      ],
    );
  }

  @override
  Future<CommentReplyPageData?> getBookReviewReplies(
    String commentId, {
    String bookId = '',
    String cursor = '',
    int count = 20,
  }) async {
    reviewReplyCalls.add((
      commentId: commentId,
      bookId: bookId,
      cursor: cursor,
    ));
    return const CommentReplyPageData(
      total: 1,
      hasMore: false,
      cursor: '1',
      replies: [
        CommentReplyItem(
          replyId: 'rep-1',
          parentCommentId: 'rev-1',
          userName: '同好书友',
          text: '写得非常中肯',
          createTime: 1798500100,
          diggCount: 5,
        ),
      ],
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('段评与书评网关新通道协议测试', () {
    test('段评列表通过 reading/ugc/idea/comment_list/v/ 正确解析正文、配图与头衔', () async {
      final client = _MockHttpClient((req) async {
        expect(req.isPost, false);
        expect(req.uri.path, '/reading/ugc/idea/comment_list/v/');
        expect(req.uri.queryParameters['book_id'], 'b1');
        expect(req.uri.queryParameters['item_id'], 'c1');
        expect(req.uri.queryParameters['para_index'], '2');
        expect(req.uri.queryParameters['item_version'], '0');
        expect(req.uri.queryParameters['sort'], '3');
        expect(req.uri.queryParameters['offset'], '20');
        return _Response({
          'code': 0,
          'data': {
            'count': 88,
            'has_more': true,
            'next_offset': 40,
            'para_src_content': '这是被引用的正文段落',
            'comments': [
              {
                'comment_id': 'idea-1',
                'text': '这一段太精彩了',
                'create_timestamp': 1798500000,
                'digg_count': 66,
                'reply_count': 4,
                'image_data': [
                  {
                    'web_uri':
                        'https://p3-reading-sign.fqnovelpic.com/tos-cn-i-1yzifmftcy/img1~tplv-s85hriknmn-jpeg-v1:300:0.jpeg?x-signature=abc',
                    'expand_web_url':
                        'https://p3-reading-sign.fqnovelpic.com/tos-cn-i-1yzifmftcy/img1~tplv-s85hriknmn-jpeg.jpeg?x-signature=def',
                  },
                ],
                'user_info': {
                  'user_id': 'u1',
                  'user_name': '段评书友',
                  'user_avatar':
                      'https://p3-reading-sign.fqnovelpic.com/tos-cn-i-1yzifmftcy/av1~tplv-s85hriknmn-jpeg-v1:144:0.jpeg?x-signature=xyz',
                  'is_author': true,
                  'is_vip': true,
                  'user_title_infos': [
                    {'title_text': '作家Lv.5', 'is_author_title': true},
                    {'title_text': '运营官', 'is_author_title': false},
                  ],
                  'user_sticker': {
                    'is_worn': true,
                    'sticker': {'name': '小有名气'},
                  },
                },
              },
            ],
          },
        });
      });

      final page = await FanqieMobileGateway(
        client: client,
      ).fetchParagraphComments('b1', 'c1', 2, sort: 3, cursor: '20', count: 20);
      expect(page, isNotNull);
      expect(page!.total, 88);
      expect(page.hasMore, true);
      expect(page.cursor, '40');
      final item = page.comments.single;
      expect(item.id, 'idea-1');
      expect(item.paraIndex, 2);
      expect(item.paraSrcContent, '这是被引用的正文段落');
      expect(item.isAuthor, true);
      expect(item.isVip, true);
      expect(item.titles, containsAll(['作者', '运营官', '小有名气']));
      expect(
        item.images.single,
        'https://p3-novel.byteimg.com/tos-cn-i-1yzifmftcy/img1~tplv-1yzifmftcy-expand:800:0:0.webp',
      );
      expect(
        item.avatar,
        'https://p3-novel.byteimg.com/tos-cn-i-1yzifmftcy/av1~tplv-1yzifmftcy-expand:144:0:0.webp',
      );
    });

    test('无评论段落返回 comments: null 时解析为空分页而非失败', () async {
      final client = _MockHttpClient(
        (_) async => _Response({
          'code': 0,
          'data': {
            'comments': null,
            'count': 0,
            'has_more': false,
            'next_offset': 0,
          },
        }),
      );
      final page = await FanqieMobileGateway(
        client: client,
      ).fetchParagraphComments('b1', 'c1', 5);
      expect(page, isNotNull);
      expect(page!.comments, isEmpty);
      expect(page.total, 0);
      expect(page.hasMore, false);
    });

    test('全书书评通过 reading/ugc/novel_comment/book/v/ 区分热门与最新排序并保留服务端分页', () async {
      final client = _MockHttpClient((req) async {
        expect(req.isPost, false);
        expect(req.uri.path, '/reading/ugc/novel_comment/book/v/');
        expect(req.uri.queryParameters['book_id'], 'book_1');
        final sort = req.uri.queryParameters['sort'];
        return _Response({
          'code': 0,
          'data': {
            'comment_cnt': 5186,
            'has_more': true,
            'next_offset': 3,
            'comment': [
              {
                'comment_id': sort == 'time' ? 'latest-1' : 'hot-1',
                'text': sort == 'time' ? '最新发布的书评' : '高赞热门书评',
                'score': '10',
                'digg_count': sort == 'time' ? 1 : 230,
                'reply_count': 28,
                'create_timestamp': 1798530728,
                'user_info': {'user_name': '评书人', 'user_id': 'u2'},
              },
            ],
          },
        });
      });

      final gateway = FanqieMobileGateway(client: client);
      final hot = await gateway.fetchBookReviews('book_1', sort: 1, count: 3);
      final latest = await gateway.fetchBookReviews(
        'book_1',
        sort: 3,
        count: 3,
      );

      expect(client.requests[0].uri.queryParameters['sort'], '1');
      expect(client.requests[1].uri.queryParameters['sort'], 'time');
      expect(hot!.total, 5186);
      expect(hot.cursor, '3');
      expect(hot.hasMore, true);
      expect(hot.comments.single.id, 'hot-1');
      expect(hot.comments.single.score, 10);
      expect(hot.comments.single.replyCount, 28);
      expect(latest!.comments.single.id, 'latest-1');
    });

    test('书评二级回复使用 comment_type=2/group_type=1 且支持 reply/topic 兜底', () async {
      var failPrimary = false;
      final client = _MockHttpClient((req) async {
        if (req.uri.path.contains('/novel/commentapi/reply/list/')) {
          if (failPrimary) {
            return _Response({'Code': 110001, 'Message': '未知异常'});
          }
          expect(req.body['comment_type'], 2);
          expect(req.body['group_type'], 1);
          expect(req.body['group_id'], 'book_1');
          return _Response({
            'code': 0,
            'data': {
              'comment_list_info': {
                'cursor': '5',
                'has_more': true,
                'total': 28,
              },
              'reply_list': [
                {
                  'reply_id': 'r1',
                  'Common': {
                    'content': {'text': '主通道书评回复'},
                    'user_info': {
                      'base_info': {'user_name': '书友A', 'user_id': 'ua'},
                    },
                    'create_timestamp': 1798500000,
                  },
                  'stat': {'digg_count': 12},
                },
              ],
            },
          });
        }
        expect(req.uri.path, '/reading/ugc/reply/topic/v/');
        expect(req.uri.queryParameters['service_id'], '2');
        return _Response({
          'code': 0,
          'data': {
            'count': 28,
            'has_more': true,
            'next_offset': 5,
            'reply_list': [
              {
                'reply_id': 'r2',
                'reply_to_reply_id': '0',
                'text': '兜底通道书评回复',
                'create_timestamp': 1798500100,
                'digg_count': 7,
                'user_info': {'user_name': '书友B', 'user_id': 'ub'},
              },
            ],
          },
        });
      });

      final gateway = FanqieMobileGateway(client: client);
      final primary = await gateway.fetchCommentReplies(
        'rev_1',
        bookId: 'book_1',
        isBookReview: true,
      );
      expect(primary!.total, 28);
      expect(primary.replies.single.text, '主通道书评回复');

      failPrimary = true;
      final fallback = await gateway.fetchCommentReplies(
        'rev_1',
        bookId: 'book_1',
        isBookReview: true,
      );
      expect(fallback!.total, 28);
      expect(fallback.cursor, '5');
      expect(fallback.replies.single.text, '兜底通道书评回复');
      expect(fallback.replies.single.parentReplyId, isNull);
    });

    test('段评统计主通道失败时自动回退至 reading/ugc/idea/list/v/', () async {
      final client = _MockHttpClient((req) async {
        if (req.uri.path.contains('/novel/commentapi/idea/list/')) {
          return _Response({'Code': 110001}, statusCode: 503);
        }
        expect(req.uri.path, '/reading/ugc/idea/list/v/');
        expect(req.uri.queryParameters['item_version'], '0');
        return _Response({
          'code': 0,
          'data': {
            'idea_data': {
              '0': {'idea_count': 12},
              '3': {'idea_count': 5},
            },
          },
        });
      });
      final stats = await FanqieMobileGateway(
        client: client,
      ).fetchChapterCommentStats('item_1', bookId: 'book_1');
      expect(stats, isNotNull);
      expect(stats!.getCount(0), 12);
      expect(stats.getCount(3), 5);
      expect(stats.totalCount, 17);
    });

    test('书籍详情支持移动端接口补齐评分并在网页详情失败时兜底', () async {
      final dir = await Directory.systemTemp.createTemp('detail-enrich-');
      addTearDown(() => dir.delete(recursive: true));

      final mobileClient = _MockHttpClient((req) async {
        expect(req.uri.path, '/reading/bookapi/detail/v/');
        return _Response({
          'code': 0,
          'data': {
            'book_id': 'b1',
            'book_name': '移动端新书名',
            'author': '测试作者',
            'abstract': '移动端完整简介内容',
            'category': '玄幻',
            'tags': '玄幻,热血,系统',
            'score': '9.2',
            'word_number': '1234567',
            'serial_count': '320',
            'creation_status': '1',
          },
        });
      });
      final gateway = FanqieMobileGateway(client: mobileClient);

      // 场景1：网页详情成功但缺失 score，应保留网页书名并补齐 score 与多标签
      final webWithNoScore = FanqieBackendEngine(
        cache: ReaderCacheService(documents: () async => dir),
        mobileGateway: gateway,
        client: MockClient(
          (_) async => http.Response(
            'window.__INITIAL_STATE__ = ${jsonEncode({
              'page': {
                'bookId': 'b1',
                'bookName': '网页原书名',
                'author': '测试作者',
                'abstract': '网页简介',
                'category': '玄幻',
                'creationStatus': 1,
              },
            })};',
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          ),
        ),
      );
      addTearDown(webWithNoScore.dispose);
      final enriched = await webWithNoScore.getBookDetail('b1');
      expect(enriched, isNotNull);
      expect(enriched!.bookName, '网页原书名');
      expect(enriched.score, '9.2');
      expect(enriched.tags, ['玄幻', '热血', '系统']);

      // 场景2：网页详情被风控拦截，自动回退移动端详情
      final webBlocked = FanqieBackendEngine(
        cache: ReaderCacheService(documents: () async => dir),
        mobileGateway: gateway,
        client: MockClient((_) async => http.Response('blocked', 403)),
      );
      addTearDown(webBlocked.dispose);
      final fallback = await webBlocked.getBookDetail('b1');
      expect(fallback, isNotNull);
      expect(fallback!.bookName, '移动端新书名');
      expect(fallback.score, '9.2');
      expect(fallback.creationStatus, '连载中');
    });
  });

  group('书评抽屉与阅读器书评入口组件测试', () {
    testWidgets('书评抽屉展示评分、切换最新排序并走书评二级回复接口', (tester) async {
      final api = _BookReviewSheetApi();
      addTearDown(api.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ParagraphCommentSheet(
              bookId: 'book_review_1',
              chapterId: '',
              paraIndex: 0,
              paraText: '',
              chapterTitle: '测试书名',
              isBookReview: true,
              backgroundColor: Colors.white,
              textColor: Colors.black,
              secondaryColor: Colors.grey,
              highlightColor: Colors.amber,
              apiService: api,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('书籍评价'), findsOneWidget);
      expect(find.text('热门书评内容'), findsOneWidget);
      expect(find.text('10分'), findsOneWidget);
      expect(find.text('查看 2 条回复'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('toggle-replies-comment:rev-1')));
      await tester.pumpAndSettle();
      expect(find.text('写得非常中肯'), findsOneWidget);
      expect(api.reviewReplyCalls, hasLength(1));
      expect(api.reviewReplyCalls.single.commentId, 'rev-1');
      expect(api.reviewReplyCalls.single.bookId, 'book_review_1');

      await tester.tap(find.textContaining('最新'));
      await tester.pumpAndSettle();
      expect(find.text('最新书评内容'), findsOneWidget);
      expect(api.reviewListCalls.last.sort, 3);
      expect(tester.takeException(), isNull);
    });

    testWidgets('阅读器更多阅读工具提供读者书评入口并可打开书评抽屉', (tester) async {
      SharedPreferences.setMockInitialValues({});
      const native = MethodChannel('com.fanqie.fanqie_flutter/download');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(native, (_) async => null);
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(native, null),
      );

      final api = _BookReviewSheetApi();
      addTearDown(api.dispose);
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: ReaderScreen(
            book: Book(
              bookId: 'reader-review-entry',
              bookName: '阅读器书评入口测试',
              author: '作者',
            ),
            chapters: [
              Chapter(itemId: 'ch1', title: '第一章', content: '测试正文内容。'),
            ],
            apiService: api,
            resumeSavedPosition: false,
          ),
        ),
      );
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      await tester.tapAt(const Offset(200, 400));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('更多选项'));
      await tester.pumpAndSettle();

      final reviewEntry = find.text('读者书评');
      expect(reviewEntry, findsOneWidget);
      await tester.ensureVisible(reviewEntry);
      await tester.tap(reviewEntry);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final sheet = tester.widget<ParagraphCommentSheet>(
        find.byType(ParagraphCommentSheet),
      );
      expect(sheet.isBookReview, true);
      expect(sheet.bookId, 'reader-review-entry');
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  });
}
