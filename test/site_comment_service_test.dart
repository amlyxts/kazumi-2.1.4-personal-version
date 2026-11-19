// [my新增] 源站评论 HTML 解析单测 — 时间错位问题 2 回归防线:
// 头行相对时间 (含「N年前」) 必须拆进 timeText, 不许粘在昵称尾部。
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/site_comment/site_comment_service.dart';

void main() {
  group('SiteCommentService.parseCommentsHtml', () {
    test('「N年前」拆进 timeText, 昵称干净', () {
      const html = '<div class="report-btn-wrapper">'
          '<div class="comment-index-text">testerA 4年前</div>'
          '<div class="comment-text">第一条内容</div>'
          '<div>more_vert</div><div>thumb_up 12</div>'
          '<div class="reply-section-wrapper">'
          '<button class="load-replies-btn">展开 2 条回复</button></div>'
          '<div class="report-btn-wrapper">'
          '<div class="comment-index-text">testerB 1年前</div>'
          '<div class="comment-text">第二条内容</div>'
          '<div>more_vert</div><div>thumb_up 3</div>';
      final items = SiteCommentService.parseCommentsHtml(html);
      expect(items, hasLength(2));
      expect(items[0].user, 'testerA');
      expect(items[0].user.contains('4年前'), isFalse);
      expect(items[0].timeText, '4年前');
      expect(items[1].user, 'testerB');
      expect(items[1].user.contains('1年前'), isFalse);
      expect(items[1].timeText, '1年前');
    });

    test('天/绝对日期形态不回归', () {
      const html = '<div class="report-btn-wrapper">'
          '<div class="comment-index-text">testerC 3天前</div>'
          '<div class="comment-text">内容</div>'
          '<div>more_vert</div>'
          '<div class="report-btn-wrapper">'
          '<div class="comment-index-text">testerD 2024-05-01</div>'
          '<div class="comment-text">内容二</div>'
          '<div>more_vert</div>';
      final items = SiteCommentService.parseCommentsHtml(html);
      expect(items[0].timeText, '3天前');
      expect(items[0].user, 'testerC');
      expect(items[1].timeText, '2024-05-01');
      expect(items[1].user, 'testerD');
    });
  });
}
