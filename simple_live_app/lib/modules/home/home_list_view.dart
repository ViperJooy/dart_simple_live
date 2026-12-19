import 'package:flutter/material.dart';

import 'package:get/get.dart';
import 'package:simple_live_app/app/app_style.dart';
import 'package:simple_live_app/app/zeekr.dart';
import 'package:simple_live_app/modules/home/home_list_controller.dart';
import 'package:simple_live_app/widgets/keep_alive_wrapper.dart';
import 'package:simple_live_app/widgets/live_room_card.dart';
import 'package:simple_live_app/widgets/page_grid_view.dart';

class HomeListView extends StatelessWidget {
  final String tag;
  const HomeListView(this.tag, {Key? key}) : super(key: key);
  HomeListController get controller => Get.find<HomeListController>(tag: tag);
  @override
  Widget build(BuildContext context) {
    var c = MediaQuery.of(context).size.width ~/ 200;
    if (c < 2) {
      c = 2;
    }
    Widget grid({double? rowHeight}) {
      return PageGridView(
        pageController: controller,
        padding: rowHeight == null
            ? AppStyle.edgeInsetsA12
            : const EdgeInsets.fromLTRB(12, 8, 12, 4),
        firstRefresh: true,
        mainAxisSpacing: rowHeight == null ? 12 : 8,
        crossAxisSpacing: 12,
        crossAxisCount: c,
        itemBuilder: (_, i) => LiveRoomCard(
          controller.site,
          controller.list[i],
          height: rowHeight,
        ),
      );
    }

    return KeepAliveWrapper(
      child: !isZeekr
          ? grid()
          : LayoutBuilder(
              builder: (context, constraints) {
                // 顶部 8、两处行距各 8、底部 4，第四行从视口下方 4 处开始。
                final rowHeight = (constraints.maxHeight - 28) / 3;
                if (!rowHeight.isFinite || rowHeight < 136 || c < 5) {
                  return grid();
                }
                return grid(rowHeight: rowHeight);
              },
            ),
    );
  }
}
