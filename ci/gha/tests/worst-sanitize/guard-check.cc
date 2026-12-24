/* Checks the guards themselves (AddressSanitizer, UndefinedBehaviorSanitizer,
   ThreadSanitizer) with the two kinds of coroutines that Nix uses: `asio::spawn`,
   as in `DerivationBuildingGoal::buildRemotely`, and inside it Boost.Coroutine2,
   as in `sinkToSource`.

   The `clean` modes make no mistake, so an alarm there is a false one. Every other
   mode makes one mistake on purpose, in a coroutine that has paused before. The
   guard must find it, in a function whose name starts with `mistake`. */

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/bind_cancellation_slot.hpp>
#include <boost/asio/cancellation_signal.hpp>
#include <boost/asio/detached.hpp>
#include <boost/asio/error.hpp>
#include <boost/asio/executor_work_guard.hpp>
#include <boost/asio/io_context.hpp>
#include <boost/asio/post.hpp>
#include <boost/asio/spawn.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/context/protected_fixedsize_stack.hpp>
#include <boost/coroutine2/coroutine.hpp>

#include <array>
#include <climits>
#include <cstddef>
#include <cstring>
#include <exception>
#include <future>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string_view>
#include <thread>
#include <utility>

#include <sys/wait.h>
#include <unistd.h>

namespace asio = boost::asio;

namespace {

using Inner = boost::coroutines2::coroutine<int>;

constexpr std::size_t outerStackSize = 1024 * 1024;
constexpr std::size_t innerStackSize = 512 * 1024;

/* Makes the compiler believe that somebody looks at the memory. */
void keep(void * p)
{
    asm volatile("" : : "r"(p) : "memory");
}

/* Fills a lot of stack. Returns 4096 for each level. */
[[gnu::noinline]] int fillAndSum(int depth)
{
    std::array<char, 4096> buf;
    std::memset(buf.data(), 1, buf.size());
    keep(buf.data());
    int sum = depth > 0 ? fillAndSum(depth - 1) : 0;
    for (auto c : buf)
        sum += c;
    return sum;
}

/* Fills a lot of stack and leaves it with an exception. */
[[gnu::noinline]] void fillAndThrow(int depth)
{
    std::array<char, 4096> buf;
    std::memset(buf.data(), 1, buf.size());
    keep(buf.data());
    if (depth == 0)
        throw std::runtime_error("thrown on purpose");
    fillAndThrow(depth - 1);
    keep(buf.data());
}

bool throwAndCatch(int depth)
{
    try {
        fillAndThrow(depth);
    } catch (std::runtime_error &) {
        /* Never pause in here. Nix does not do it either. */
        return true;
    }
    return false;
}

[[gnu::noinline]] char mistakeUseAfterFree()
{
    char * p = new char[100];
    keep(p);
    delete[] p;
    return *static_cast<volatile char *>(p + 50);
}

[[gnu::noinline]] int mistakeOverflow(int big)
{
    return big + 5;
}

int shared = 0;

[[gnu::noinline]] void mistakeRace()
{
    ++shared;
    keep(&shared);
}

/* Starts a stackful coroutine the way `buildRemotely` does. */
template<typename F, typename Token>
void start(asio::io_context & ctx, F f, Token token)
{
    asio::any_io_executor ex = ctx.get_executor();
    asio::spawn(
        ex,
        std::allocator_arg,
        boost::context::protected_fixedsize_stack(outerStackSize),
        std::move(f),
        std::move(token));
}

/* Reads from a second coroutine, which pauses the outer one, as a copy from a
   remote machine does. Returns how many numbers arrived. */
int readFromInner(asio::io_context & ctx, asio::yield_context yield, int failAt, int stopAt)
{
    int seen = 0;
    try {
        Inner::pull_type inner(boost::context::protected_fixedsize_stack(innerStackSize), [&](Inner::push_type & push) {
            for (int i = 0; i < 10; ++i) {
                asio::post(ctx, yield);
                fillAndSum(10);
                if (i == failAt)
                    throw std::runtime_error("the source failed");
                push(i);
            }
        });
        while (inner && seen != stopAt) {
            ++seen;
            inner();
        }
        /* Leaving early throws the inner coroutine away in the middle. */
    } catch (std::runtime_error &) {
    }
    return seen;
}

bool cleanCoroutine(asio::io_context & ctx, asio::yield_context yield)
{
    if (!throwAndCatch(5))
        return false;
    for (int round = 0; round < 5; ++round) {
        asio::post(ctx, yield);
        if (fillAndSum(40) != 41 * 4096)
            return false;
        if (readFromInner(ctx, yield, -1, -1) != 10)
            return false;
        if (readFromInner(ctx, yield, 5, -1) != 5)
            return false;
        if (readFromInner(ctx, yield, -1, 7) != 7)
            return false;
    }
    return true;
}

/* Ten coroutines on one thread. */
bool clean()
{
    asio::io_context ctx;
    int good = 0;
    for (int i = 0; i < 10; ++i)
        start(
            ctx,
            [&](asio::yield_context yield) {
                if (cleanCoroutine(ctx, yield))
                    ++good;
            },
            asio::detached);
    ctx.run();
    return good == 10;
}

/* Another thread stops a waiting coroutine, as Ctrl-C does in `Worker::run`. */
bool cleanThreads()
{
    asio::io_context ctx;
    asio::steady_timer never(ctx, asio::steady_timer::time_point::max());
    asio::cancellation_signal stop;
    bool stopped = false;

    start(
        ctx,
        [&](asio::yield_context yield) {
            boost::system::error_code ec;
            never.async_wait(yield[ec]);
            stopped = ec == asio::error::operation_aborted;
        },
        asio::bind_cancellation_slot(stop.slot(), asio::detached));

    std::thread other([&]() { asio::post(ctx, [&]() { stop.emit(asio::cancellation_type::terminal); }); });
    ctx.run();
    other.join();
    return stopped;
}

/* An exception goes from one thread to another, as after a failed download. Both
   look at it, and the last one frees it. This is correct: the C++ library counts
   the users. But it counts where ThreadSanitizer cannot see it. */
bool cleanException()
{
    asio::io_context ctx;
    auto work = asio::make_work_guard(ctx);
    bool arrived = false;

    std::thread other([&]() {
        try {
            fillAndThrow(5);
        } catch (std::runtime_error & here) {
            asio::post(ctx, [&arrived, error = std::current_exception()]() {
                try {
                    std::rethrow_exception(error);
                } catch (std::runtime_error & there) {
                    arrived = std::string_view(there.what()) == "thrown on purpose";
                }
            });
            keep(const_cast<char *>(here.what()));
        }
    });

    ctx.run_one();
    other.join();
    return arrived;
}

/* Many errors on the stack of one coroutine. Without the annotated stacks,
   AddressSanitizer cannot clean up after them. */
bool cleanManyErrors()
{
    asio::io_context ctx;
    bool good = false;
    start(
        ctx,
        [&](asio::yield_context yield) {
            for (int i = 0; i < 200; ++i) {
                asio::post(ctx, yield);
                if (!throwAndCatch(20) || fillAndSum(40) != 41 * 4096)
                    return;
            }
            good = true;
        },
        asio::detached);
    ctx.run();
    return good;
}

/* Makes one mistake in a coroutine that has paused before. */
template<typename F>
bool mistake(F f)
{
    asio::io_context ctx;
    bool done = false;
    start(
        ctx,
        [&](asio::yield_context yield) {
            asio::post(ctx, yield);
            fillAndSum(5);
            f();
            asio::post(ctx, yield);
            done = true;
        },
        asio::detached);
    ctx.run();
    return done;
}

bool race()
{
    std::thread other(mistakeRace);
    bool done = mistake(mistakeRace);
    other.join();
    return done;
}

/* The same race in the child of a program that has a second thread. The daemon
   makes such a child for each client. */
bool raceAfterFork()
{
    std::promise<void> release;
    auto released = release.get_future();
    std::thread other([&]() { released.wait(); });

    pid_t child = fork();
    if (child == 0)
        _exit(race() ? 0 : 1);

    int status = 1;
    if (child > 0)
        waitpid(child, &status, 0);
    release.set_value();
    other.join();
    return status == 0;
}

bool run(std::string_view mode)
{
    if (mode == "clean")
        return clean();
    if (mode == "clean-threads")
        return cleanThreads();
    if (mode == "clean-exception")
        return cleanException();
    if (mode == "clean-many-errors")
        return cleanManyErrors();
    if (mode == "use-after-free")
        return mistake([]() { mistakeUseAfterFree(); });
    if (mode == "overflow")
        return mistake([]() {
            volatile int big = INT_MAX - 1;
            std::cout << mistakeOverflow(big) << "\n";
        });
    if (mode == "race")
        return race();
    if (mode == "race-after-fork")
        return raceAfterFork();
    std::cerr << "unknown mode '" << mode << "'\n";
    return false;
}

} // namespace

int main(int argc, char ** argv)
{
    std::string_view mode = argc == 2 ? argv[1] : "";
    bool good = run(mode);
    std::cout << mode << (good ? ": came to its end\n" : ": did not do what it should\n");
    return good ? 0 : 1;
}
