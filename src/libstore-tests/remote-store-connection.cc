#include "nix/store/remote-store-connection.hh"

#include <gtest/gtest.h>

namespace nix {

/* `~BasicClientConnection` flushes `to`, so the streams must still be alive
   then. Reliable only with the address sanitizer. */
TEST(RemoteStoreConnection, destructorFlushesIntoALiveStream)
{
    struct RecordingSink : BufferedSink
    {
        std::string & written;

        RecordingSink(std::string & written)
            : written(written)
        {
        }

        void writeUnbuffered(std::string_view data) override
        {
            written.append(data);
        }
    };

    struct TestConnection : RemoteStore::Connection
    {
        using RemoteStore::Connection::Connection;

        Descriptor fromFd() const override
        {
            return INVALID_DESCRIPTOR;
        }

        Descriptor toFd() const override
        {
            return INVALID_DESCRIPTOR;
        }

        void closeWrite() override {}
    };

    std::string written;
    {
        TestConnection conn(std::make_unique<RecordingSink>(written), std::make_unique<FdSource>());
        conn.to << "unflushed";
        EXPECT_EQ(written, "");
    }
    EXPECT_NE(written.find("unflushed"), std::string::npos);
}

} // namespace nix
