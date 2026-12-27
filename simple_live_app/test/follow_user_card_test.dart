import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:remixicon/remixicon.dart';
import 'package:simple_live_app/models/db/follow_user.dart';
import 'package:simple_live_app/widgets/follow_user_card.dart';

FollowUser _buildUser({
  String id = 'bilibili_1001',
  String roomId = '1001',
  String siteId = 'bilibili',
  String userName = '测试主播',
  int status = 0,
  String title = '',
  int online = 0,
  String? liveStartTime,
}) {
  final user = FollowUser(
    id: id,
    roomId: roomId,
    siteId: siteId,
    userName: userName,
    face: '',
    addTime: DateTime(2026, 1, 1),
  );
  user.liveStatus.value = status;
  user.cover.value = '';
  user.title.value = title;
  user.online.value = online;
  user.liveStartTime = liveStartTime;
  return user;
}

Widget _wrapCard(Widget child) {
  return GetMaterialApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 170,
          child: child,
        ),
      ),
    ),
  );
}

void main() {
  testWidgets(
      'FollowUserCard renders live info without overflow on 170px width',
      (tester) async {
    final startTs =
        ((DateTime.now().millisecondsSinceEpoch ~/ 1000) - 3900).toString();
    final user = _buildUser(
      status: 2,
      userName: '非常非常长的主播昵称测试溢出',
      title: '这是一个很长的直播间标题用于验证单行截断和布局不会溢出',
      online: 12345,
      liveStartTime: startTs,
    );

    await tester.pumpWidget(_wrapCard(FollowUserCard(
      item: user,
      onTap: () {},
      onSetTag: () {},
      onRemove: () {},
    )));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.text('直播中'), findsOneWidget);
    expect(find.text('这是一个很长的直播间标题用于验证单行截断和布局不会溢出'), findsOneWidget);
    expect(find.text('1.2万'), findsOneWidget);
    expect(find.textContaining('1小时'), findsOneWidget);
    expect(find.text('非常非常长的主播昵称测试溢出'), findsOneWidget);
  });

  testWidgets('FollowUserCard renders offline state cleanly', (tester) async {
    final user = _buildUser(
      status: 1,
      userName: '离线主播',
      title: '不应显示的标题',
      online: 999,
    );

    await tester.pumpWidget(_wrapCard(FollowUserCard(item: user)));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.text('未开播'), findsOneWidget);
    expect(find.text('离线主播'), findsOneWidget);
    expect(find.text('哔哩哔哩'), findsOneWidget);
    expect(find.text('不应显示的标题'), findsNothing);
    expect(find.text('999'), findsNothing);
  });

  testWidgets('FollowUserCard keeps identical height across all states',
      (tester) async {
    final liveLong = _buildUser(
      id: 'b_1',
      status: 2,
      userName: '长标题主播',
      title: '非常非常非常非常非常非常非常非常长的直播间标题用于测试卡片高度一致性',
      online: 8888,
    );
    final liveShort = _buildUser(
      id: 'b_2',
      status: 2,
      userName: '短标题主播',
      title: 'hi',
      online: 12,
    );
    final offline = _buildUser(
      id: 'b_3',
      status: 1,
      userName: '离线主播',
    );

    final keyLong = GlobalKey();
    final keyShort = GlobalKey();
    final keyOffline = GlobalKey();

    await tester.pumpWidget(
      GetMaterialApp(
        home: Scaffold(
          body: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 170,
                child: FollowUserCard(
                  key: keyLong,
                  item: liveLong,
                  onSetTag: () {},
                  onRemove: () {},
                ),
              ),
              SizedBox(
                width: 170,
                child: FollowUserCard(
                  key: keyShort,
                  item: liveShort,
                  onSetTag: () {},
                  onRemove: () {},
                ),
              ),
              SizedBox(
                width: 170,
                child: FollowUserCard(
                  key: keyOffline,
                  item: offline,
                  onSetTag: () {},
                  onRemove: () {},
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    final hLong = tester.getSize(find.byKey(keyLong)).height;
    final hShort = tester.getSize(find.byKey(keyShort)).height;
    final hOffline = tester.getSize(find.byKey(keyOffline)).height;

    expect(hLong, closeTo(hShort, 0.01));
    expect(hLong, closeTo(hOffline, 0.01));
  });

  testWidgets('FollowUserCard updates reactively from loading to live',
      (tester) async {
    final user = _buildUser(status: 0, userName: '切换主播');

    await tester.pumpWidget(_wrapCard(FollowUserCard(item: user)));
    await tester.pump();

    expect(find.text('读取中'), findsOneWidget);
    expect(find.text('开播啦'), findsNothing);

    user.liveStatus.value = 2;
    user.title.value = '开播啦';
    user.online.value = 567;
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.text('直播中'), findsOneWidget);
    expect(find.text('开播啦'), findsOneWidget);
    expect(find.text('567'), findsOneWidget);
  });

  testWidgets('FollowUserCard triggers tap, longPress, and popup menu actions',
      (tester) async {
    int tapCount = 0;
    int longPressCount = 0;
    int setTagCount = 0;
    int removeCount = 0;

    final user = _buildUser(status: 2, userName: '交互主播', title: '交互测试');

    await tester.pumpWidget(_wrapCard(FollowUserCard(
      item: user,
      onTap: () => tapCount++,
      onLongPress: () => longPressCount++,
      onSetTag: () => setTagCount++,
      onRemove: () => removeCount++,
    )));
    await tester.pump();

    await tester.tap(find.text('交互测试'));
    await tester.pump();
    expect(tapCount, 1);

    await tester.longPress(find.text('交互测试'));
    await tester.pump();
    expect(longPressCount, 1);

    await tester.tap(find.byIcon(Remix.more_2_fill));
    await tester.pumpAndSettle();
    await tester.tap(find.text('设置标签'));
    await tester.pumpAndSettle();
    expect(setTagCount, 1);

    await tester.tap(find.byIcon(Remix.more_2_fill));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消关注'));
    await tester.pumpAndSettle();
    expect(removeCount, 1);
  });
}
