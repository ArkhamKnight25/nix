#pragma once
///@file

#include "nix/util/logging.hh"
#include "nix/util/serialise.hh"
#include "nix/util/processes.hh"
#include "nix/store/machines.hh"
#include "nix/store/store-api.hh"

#include <chrono>
#include <functional>

namespace nix {

/**
 * @note Sometimes this is owned by the `Worker`, and sometimes it is
 * owned by a `Goal`. This is for efficiency: rather than starting the
 * hook every time we want to ask whether we can run a remote build
 * (which can be very often), we reuse a hook process for answering
 * those queries until it accepts a build.  So if there are N
 * derivations to be built, at most N hooks will be started.
 */
struct HookInstance
{
    /**
     * Pipes for talking to the build hook.
     */
    Pipe toHook;

    /**
     * Pipe for the hook's standard output/error.
     */
    Pipe fromHook;

    /**
     * Pipe for the builder's standard output/error.
     */
    Pipe builderOut;

    /**
     * The process ID of the hook.
     */
    Pid pid;

    FdSink sink;

    std::map<ActivityId, Activity> activities;

    /**
     * Whether it still owes an answer, or has accepted a build: no other goal may ask it then.
     */
    bool inUse = false;

    HookInstance(const Strings & buildHook, std::chrono::milliseconds timeout);

    ~HookInstance();
};

/**
 * The default build hook.
 */
int main_build_remote(int argc, char ** argv, void (*initPlugins)());

/**
 * Find the best machine that can do a build now, and lock one of its
 * slots.
 *
 * @return Whether there is such a machine, even if it has no free slot.
 */
bool selectRemoteMachine(
    Store & store,
    Machines & machines,
    const std::string & neededSystem,
    const StringSet & requiredFeatures,
    Machine *& bestMachine,
    AutoCloseFD & bestSlotLock);

/**
 * Copy the inputs to a machine, build there and copy the outputs back.
 *
 * @param waitForUploadLock Returns false if that took too long.
 */
void buildOnRemoteMachine(
    ref<Store> store,
    ref<Store> sshStore,
    const std::string & storeUri,
    const std::optional<StorePath> & drvPath,
    const StorePathSet & inputs,
    const StringSet & wantedOutputs,
    fun<bool(Descriptor)> waitForUploadLock);

} // namespace nix
