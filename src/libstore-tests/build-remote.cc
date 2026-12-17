#include "nix/store/build/build-remote.hh"
#include "nix/store/globals.hh"
#include "nix/store/machine-selection.hh"
#include "nix/store/store-open.hh"
#include "nix/util/file-system.hh"
#include "nix/util/finally.hh"

#include <gtest/gtest.h>

namespace nix {

/* If the hook answered before reading the request, it could exit while its
   parent is still writing, which then fails with EPIPE. */
TEST(serveBuildHook, readsTheWholeRequestBeforeDecliningPermanently)
{
    auto & builders = settings.getWorkerSettings().builders;
    Finally restoreBuilders{[&builders, old = builders.get()]() { builders.assign(old); }};
    builders.assign("");

    auto store = openStore("dummy://");

    StringSink request;
    request << "try" << 1 << "TEST_ARCH-TEST_OS" << store->printStorePath(StorePath::dummy)
            << StringSet{"big-parallel"};
    StringSource from(request.s);

    Pipe replies;
    replies.create();
    serveBuildHook(store, /*maxBuildJobs=*/1, from, replies.writeSide.get(), /*sshErrorFd=*/INVALID_DESCRIPTOR);
    replies.writeSide.close();

    EXPECT_EQ(from.pos, request.s.size());
    EXPECT_EQ(drainFD(replies.readSide.get()), "# decline-permanently\n");
}

/* A request for a busy machine is postponed, one that no machine supports is
   declined, and the hook keeps serving until the end of its input. */
TEST(serveBuildHook, postponesWhenBusyAndDeclinesTheWrongSystem)
{
    auto originalStateDir = settings.nixStateDir;
    Finally restoreStateDir([&]() { settings.nixStateDir = originalStateDir; });
    AutoDelete stateDir{createTempDir()};
    settings.nixStateDir = stateDir.path();

    auto & builders = settings.getWorkerSettings().builders;
    Finally restoreBuilders{[&builders, old = builders.get()]() { builders.assign(old); }};
    builders.assign("ssh://nowhere TEST_ARCH-TEST_OS");

    auto store = openStore("dummy://");

    /* Take the machine's only slot, as another build would. */
    auto currentLoad = getCurrentLoadDir(*store);
    createDirs(currentLoad);
    auto machines = Machine::parseConfig({settings.thisSystem}, builders.get());
    auto busy = acquireMachineSlot(currentLoad, machines, "TEST_ARCH-TEST_OS", {});
    ASSERT_TRUE(std::holds_alternative<AcquiredMachine>(busy));

    auto drvPath = store->printStorePath(StorePath::dummy);
    StringSink request;
    request << "try" << 0 << "TEST_ARCH-TEST_OS" << drvPath << StringSet{};
    request << "try" << 0 << "OTHER_ARCH-OTHER_OS" << drvPath << StringSet{};
    StringSource from(request.s);

    Pipe replies;
    replies.create();
    serveBuildHook(store, /*maxBuildJobs=*/1, from, replies.writeSide.get(), /*sshErrorFd=*/INVALID_DESCRIPTOR);
    replies.writeSide.close();

    EXPECT_EQ(from.pos, request.s.size());
    EXPECT_EQ(drainFD(replies.readSide.get()), "# postpone\n# decline\n");
}

} // namespace nix
