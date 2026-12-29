import 'package:get/get.dart';
import 'package:simple_live_app/app/controller/base_controller.dart';
import 'package:simple_live_app/app/sites.dart';

class SearchListController extends BasePageController<Object> {
  SearchListController(this.site);

  final Site site;
  String keyword = "";

  /// 搜索模式，0=直播间，1=主播
  final searchMode = 0.obs;
  final _roomIds = <String>{};
  int _generation = 0;

  void clear() {
    // 切换关键词、模式或刷新后，旧请求不能再更新列表或释放新请求的加载锁。
    _generation++;
    _roomIds.clear();
    list.clear();
    currentPage = 1;
    canLoadMore.value = false;
    pageEmpty.value = false;
    pageError.value = false;
    pageLoadding.value = false;
    loadding = false;
  }

  @override
  Future<void> refreshData() async {
    if (keyword.isEmpty) return;
    clear();
    await loadData();
  }

  @override
  Future<void> loadData() async {
    if (loadding || keyword.isEmpty || pageEmpty.value) return;
    if (currentPage > 1 && !canLoadMore.value) return;

    final generation = _generation;
    loadding = true;
    pageLoadding.value = currentPage == 1;
    pageError.value = false;
    try {
      if (searchMode.value == 1) {
        final result =
            await site.liveSite.searchAnchors(keyword, page: currentPage);
        if (generation != _generation || isClosed) return;
        _append(result.items, result.hasMore, (item) => item.roomId);
      } else {
        final result =
            await site.liveSite.searchRooms(keyword, page: currentPage);
        if (generation != _generation || isClosed) return;
        _append(result.items, result.hasMore, (item) => item.roomId);
      }
    } catch (e) {
      if (generation == _generation && !isClosed) {
        handleError(e, showPageError: currentPage == 1);
      }
    } finally {
      if (generation == _generation) {
        loadding = false;
        pageLoadding.value = false;
      }
    }
  }

  void _append<T extends Object>(
    List<T> items,
    bool hasMore,
    String Function(T) roomId,
  ) {
    final newItems = items.where((item) => _roomIds.add(roomId(item))).toList();
    if (newItems.isNotEmpty) {
      list.addAll(newItems);
      currentPage++;
    }
    pageEmpty.value = list.isEmpty;
    canLoadMore.value = hasMore && newItems.isNotEmpty;
  }
}
