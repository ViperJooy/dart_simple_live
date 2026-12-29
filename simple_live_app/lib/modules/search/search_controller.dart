import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_app/modules/search/search_list_controller.dart';

class AppSearchController extends GetxController
    with GetSingleTickerProviderStateMixin {
  final sites = Sites.supportSites;
  late final TabController tabController;
  final searchMode = 0.obs;
  final searchController = TextEditingController();

  AppSearchController({String? initialSiteId}) {
    final index = sites.indexWhere((site) => site.id == initialSiteId);
    tabController = TabController(
      length: sites.length,
      initialIndex: index < 0 ? 0 : index,
      vsync: this,
    );
    tabController.addListener(_onTabChanged);
  }

  SearchListController get _activeSearch =>
      Get.find<SearchListController>(tag: sites[tabController.index].id);

  @override
  void onInit() {
    for (var site in sites) {
      Get.put(SearchListController(site), tag: site.id);
    }
    super.onInit();
  }

  void _onTabChanged() {
    if (tabController.indexIsChanging) return;
    final controller = _activeSearch;
    if (controller.list.isEmpty && !controller.pageError.value) {
      controller.loadData();
    }
  }

  void doSearch() {
    if (searchController.text.isEmpty) return;
    for (var site in sites) {
      final controller = Get.find<SearchListController>(tag: site.id);
      controller.clear();
      controller.keyword = searchController.text;
      controller.searchMode.value = searchMode.value;
    }
    _activeSearch.loadData();
  }

  @override
  void onClose() {
    tabController.dispose();
    searchController.dispose();
    super.onClose();
  }
}
