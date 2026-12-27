import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:remixicon/remixicon.dart';
import 'package:simple_live_app/app/app_style.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_app/app/utils.dart';
import 'package:simple_live_app/models/db/follow_user.dart';
import 'package:simple_live_app/widgets/follow_user_item.dart';
import 'package:simple_live_app/widgets/net_image.dart';
import 'package:simple_live_app/widgets/shadow_card.dart';

class FollowUserCard extends StatelessWidget {
  final FollowUser item;
  final Function()? onTap;
  final Function()? onLongPress;
  final Function()? onSetTag;
  final Function()? onRemove;

  const FollowUserCard({
    required this.item,
    this.onTap,
    this.onLongPress,
    this.onSetTag,
    this.onRemove,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final site = Sites.allSites[item.siteId]!;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return ShadowCard(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Obx(() {
        final status = item.liveStatus.value;
        final cover = item.cover.value;
        final title = item.title.value;
        final online = item.online.value;
        final isLiving = status == 2;
        final showCover = isLiving && cover.isNotEmpty;
        final showTitle = isLiving && title.isNotEmpty;
        final durationText = isLiving
            ? FollowUserItem.formatLiveDuration(item.liveStartTime)
            : "";

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Stack(
              children: [
                ClipRRect(
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(8),
                    topRight: Radius.circular(8),
                  ),
                  child: showCover
                      ? NetImage(
                          cover,
                          fit: BoxFit.cover,
                          height: 110,
                          width: double.infinity,
                        )
                      : Container(
                          height: 110,
                          width: double.infinity,
                          color: Theme.of(context)
                              .colorScheme
                              .surfaceContainerHighest
                              .withAlpha(isDark ? 120 : 180),
                          alignment: Alignment.center,
                          child: Opacity(
                            opacity: status == 1 ? 0.72 : 1.0,
                            child: NetImage(
                              item.face,
                              width: 52,
                              height: 52,
                              borderRadius: 26,
                            ),
                          ),
                        ),
                ),
                Positioned(
                  left: 6,
                  top: 6,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withAlpha(140),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            color: _statusColor(status),
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          _statusText(status),
                          style: const TextStyle(
                            fontSize: 10,
                            color: Colors.white,
                            height: 1.2,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Positioned(
                  right: 6,
                  top: 6,
                  child: Container(
                    padding: const EdgeInsets.all(3),
                    decoration: BoxDecoration(
                      color: Colors.black.withAlpha(140),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Image.asset(
                      site.logo,
                      width: 14,
                      height: 14,
                    ),
                  ),
                ),
                if (isLiving && (durationText.isNotEmpty || online > 0))
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 6,
                      ),
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: [
                            Colors.black87,
                            Colors.transparent,
                          ],
                        ),
                      ),
                      child: Row(
                        children: [
                          if (durationText.isNotEmpty)
                            Expanded(
                              child: Text(
                                durationText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 10,
                                  color: Colors.white70,
                                ),
                              ),
                            )
                          else
                            const Spacer(),
                          if (online > 0) ...[
                            const Icon(
                              Remix.fire_fill,
                              color: Colors.white,
                              size: 13,
                            ),
                            AppStyle.hGap4,
                            Text(
                              Utils.onlineToString(online),
                              style: const TextStyle(
                                fontSize: 11,
                                color: Colors.white,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
              ],
            ),
            Padding(
              padding: AppStyle.edgeInsetsA8.copyWith(bottom: 4),
              child: Text(
                showTitle ? title : item.userName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14,
                  height: 1.3,
                  color: isLiving ? null : Colors.grey,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 2, 8),
              child: SizedBox(
                height: 24,
                child: Row(
                  children: [
                    if (showTitle && showCover) ...[
                      NetImage(
                        item.face,
                        width: 18,
                        height: 18,
                        borderRadius: 9,
                      ),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Text(
                        showTitle ? item.userName : site.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          height: 1.3,
                          fontSize: 12,
                          color: Colors.grey,
                        ),
                      ),
                    ),
                    if (onSetTag != null || onRemove != null)
                      SizedBox(
                        width: 24,
                        height: 24,
                        child: PopupMenuButton<int>(
                          padding: EdgeInsets.zero,
                          iconSize: 16,
                          icon: const Icon(
                            Remix.more_2_fill,
                            size: 16,
                            color: Colors.grey,
                          ),
                          itemBuilder: (context) => [
                            if (onSetTag != null)
                              const PopupMenuItem<int>(
                                value: 0,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Remix.price_tag_line),
                                    AppStyle.hGap12,
                                    Text("设置标签"),
                                  ],
                                ),
                              ),
                            if (onRemove != null)
                              const PopupMenuItem<int>(
                                value: 1,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Remix.dislike_line),
                                    AppStyle.hGap12,
                                    Text("取消关注"),
                                  ],
                                ),
                              ),
                          ],
                          onSelected: (value) {
                            if (value == 0) {
                              onSetTag?.call();
                            } else if (value == 1) {
                              onRemove?.call();
                            }
                          },
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        );
      }),
    );
  }

  Color _statusColor(int status) {
    if (status == 2) {
      return Colors.green;
    } else if (status == 1) {
      return Colors.grey.shade400;
    }
    return Colors.amber;
  }

  String _statusText(int status) {
    if (status == 2) {
      return "直播中";
    } else if (status == 1) {
      return "未开播";
    }
    return "读取中";
  }
}
