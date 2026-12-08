#include "skynet_workspace.h"
#include "workspace.hpp"

#include <cmath>
#include <cstdlib>
#include <iostream>
#include <limits>

namespace {
void check(bool value, const char* message) {
    if (!value) {
        std::cerr << message << '\n';
        std::exit(1);
    }
}
}

int main() {
    using namespace skynet;
    // Keep UTF-8 identity coverage independent of the compiler's source code page.
    constexpr auto unicodeId = u8"\u6d4b\u8bd5";
    const std::unordered_set<std::string> apps{"settings", "agent", unicodeId};
    Workspace state;
    const auto apply = [&](WorkspaceCommand command) {
        return applyWorkspace(state, command, apps);
    };
    check(apply({"open", "settings", "", {}}) == WorkspaceError::none, "open");
    check(apply({"split", "settings", "left", {}}) == WorkspaceError::none, "split");
    check(apply({"resize", "", "", 1.0 / 3}) == WorkspaceError::none, "resize");
    check(apply({"open", "agent", "", {}}) == WorkspaceError::none, "fill desktop");
    check(state.panes[0] == "settings" && state.panes[1] == "agent", "two apps");
    check(apply({"split", "settings", "right", {}}) == WorkspaceError::none, "swap");
    check(state.panes[0] == "agent" && state.panes[1] == "settings" &&
          std::abs(state.ratio - 2.0 / 3) < 0.000001, "preserve widths");
    const auto before = state;
    for (const auto ratio : {0.0, 0.32, 0.68, 1.0, std::numeric_limits<double>::quiet_NaN()}) {
        check(apply({"resize", "", "", ratio}) == WorkspaceError::invalidRatio, "reject ratio");
        check(state.panes == before.panes && state.ratio == before.ratio, "atomic rejection");
    }
    check(apply({"resize", "", "", {}}) == WorkspaceError::invalidRatio, "missing ratio");
    check(apply({"open", "missing", "", {}}) == WorkspaceError::unknownApp, "unknown app");
    check(apply({"split", "agent", "middle", {}}) == WorkspaceError::invalidEdge, "invalid edge");
    check(apply({"unknown", "", "", {}}) == WorkspaceError::unknownCommand, "unknown command");
    check(apply({"overview", "", "", {}}) == WorkspaceError::none, "overview");
    check(apply({"restore", "agent", "", {}}) == WorkspaceError::none &&
          state.panes == before.panes, "restore composition");
    check(apply({"collapse", "", "right", {}}) == WorkspaceError::none &&
          state.panes.size() == 1 && state.panes[0] == "agent" &&
          state.recent == before.recent, "collapse retains running apps");
    check(apply({"collapse", "", "left", {}}) == WorkspaceError::invalidCollapse, "inactive collapse");
    check(apply({"overview", "", "", {}}) == WorkspaceError::none, "overview again");
    check(apply({"close", "agent", "", {}}) == WorkspaceError::none &&
          state.mode == "overview" && state.panes.empty(), "empty overview");
    check(apply({"home", "", "", {}}) == WorkspaceError::none && state.mode == "desktop", "home");
    check(apply({"open", "settings", "", {}}) == WorkspaceError::none, "open for desktop collapse");
    check(apply({"split", "settings", "left", {}}) == WorkspaceError::none, "desktop split");
    check(apply({"collapse", "", "left", {}}) == WorkspaceError::none &&
          state.mode == "desktop" && state.panes.empty(), "collapse into desktop");

    // Two-tier layout independence and Dock capacity limits (wide <= 8, narrow <= 4).
    const std::unordered_set<std::string> manyApps{
        "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9"};
    Workspace tiered;
    tiered.wide.desktop = {"a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9"};
    tiered.narrow.desktop = {"a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9"};
    const auto applyTier = [&](WorkspaceCommand command) {
        return applyWorkspace(tiered, command, manyApps);
    };
    for (const auto* id : {"a1", "a2", "a3", "a4"}) {
        check(applyTier({"dock", id, "", {}, "", "narrow"}) == WorkspaceError::none,
              "fill narrow dock");
    }
    check(tiered.narrow.dock.size() == kNarrowDockLimit && tiered.wide.dock.empty(),
          "narrow dock updates do not mutate wide");
    check(applyTier({"dock", "a5", "", {}, "", "narrow"}) == WorkspaceError::dockFull &&
          tiered.narrow.dock.size() == kNarrowDockLimit &&
          tiered.narrow.desktop.size() == 5,
          "reject 5th item in narrow dock atomically");
    check(applyTier({"dock", "a4", "", {}, "a1", "narrow"}) == WorkspaceError::none &&
          tiered.narrow.dock.front() == "a4" &&
          tiered.narrow.dock.size() == kNarrowDockLimit,
          "reorder inside full narrow dock succeeds");
    for (const auto* id : {"a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8"}) {
        check(applyTier({"dock", id, "", {}, "", "wide"}) == WorkspaceError::none,
              "fill wide dock");
    }
    check(applyTier({"dock", "a9", "", {}, "", "wide"}) == WorkspaceError::dockFull &&
          tiered.wide.dock.size() == kWideDockLimit,
          "reject 9th item in wide dock atomically");
    check(applyTier({"dock", "a8", "", {}, "a1", "wide"}) == WorkspaceError::none &&
          tiered.wide.dock.front() == "a8",
          "reorder inside full wide dock succeeds");
    check(applyTier({"dock", "a1", "", {}, "", "tablet"}) == WorkspaceError::invalidTier &&
          applyTier({"undock", "a1", "", {}, "", ""}) == WorkspaceError::invalidTier,
          "reject unknown layout tiers");

    auto* handle = sk_workspace_create("apps", 0.5);
    check(handle != nullptr, "allocate C handle");
    check(sk_workspace_allow_app(handle, unicodeId) == 0, "UTF-8 identity");
    check(sk_workspace_add_pane(handle, nullptr) == 0, "null desktop");
    check(sk_workspace_add_pane(handle, unicodeId) == 0, "append app");
    check(sk_workspace_add_recent(handle, unicodeId) == 0, "append recent");
    check(sk_workspace_apply(handle, "split", unicodeId, "left", 0, 0, "", "") == 0, "C transition");
    check(sk_workspace_add_docked(handle, "wide", "agent") == 0 &&
          sk_workspace_add_desktop(handle, "narrow", "agent") == 0 &&
          sk_workspace_apply(handle, "dock", unicodeId, "", 0, 0, "agent", "wide") == 0 &&
          sk_workspace_dock_count(handle, "wide") == 2 &&
          sk_workspace_dock_count(handle, "narrow") == 0 &&
          std::string(sk_workspace_docked(handle, "wide", 0)) == unicodeId,
          "insert before a dock item in wide tier only");
    check(sk_workspace_apply(handle, "dock", unicodeId, "", 0, 0, "", "wide") == 0 &&
          sk_workspace_dock_count(handle, "wide") == 2 &&
          std::string(sk_workspace_docked(handle, "wide", 1)) == unicodeId, "reorder without duplication");
    check(sk_workspace_apply(handle, "dock", unicodeId, "", 0, 0, "missing", "wide") != 0 &&
          sk_workspace_apply(handle, "dock", "missing", "", 0, 0, "", "wide") != 0 &&
          sk_workspace_apply(handle, "dock", unicodeId, "", 0, 0, "", "invalid") != 0 &&
          sk_workspace_dock_count(handle, "wide") == 2, "reject invalid drops atomically");
    check(sk_workspace_apply(handle, "undock", unicodeId, "", 0, 0, "", "wide") == 0 &&
          sk_workspace_dock_count(handle, "wide") == 1 &&
          sk_workspace_desktop_count(handle, "wide") == 1 &&
          sk_workspace_desktop_count(handle, "narrow") == 1,
          "return to wide desktop without closing or touching narrow");
    check(sk_workspace_dock_limit("wide") == kWideDockLimit &&
          sk_workspace_dock_limit("narrow") == kNarrowDockLimit &&
          sk_workspace_dock_limit("invalid") == 0 &&
          sk_workspace_dock_limit(nullptr) == 0,
          "C ABI exposes dock limits per tier");
    check(sk_workspace_add_docked(handle, "invalid", "agent") != 0 &&
          sk_workspace_dock_count(handle, "invalid") == 0 &&
          sk_workspace_docked(handle, "invalid", 0) == nullptr,
          "C ABI rejects invalid tier");
    check(std::string(sk_workspace_pane(handle, 0)) == unicodeId &&
          sk_workspace_pane(handle, 1) == nullptr, "C snapshot");
    check(sk_workspace_recent_count(handle) == 1 &&
          std::string(sk_workspace_recent(handle, 0)) == unicodeId, "C recent");
    check(sk_workspace_pane(handle, 99) == nullptr, "C bounds");
    sk_workspace_destroy(handle);
    check(sk_workspace_apply(nullptr, "home", "", "", 0, 0, "", "") != 0, "null handle");
    std::cout << "Workspace transitions and C ABI passed\n";
}
