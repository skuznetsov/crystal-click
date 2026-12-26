require "spec"

# Keep the base shard test suite independent of the optional driver.
{% if flag?(:crystal_click_db) %}
  require "crystal-click/db"

  describe CrystalClick::DBDriver do
    it "forces unprepared execution and disables pool retries" do
      driver = CrystalClick::DBDriver.new
      options = driver.connection_options(HTTP::Params.parse(""))
      options.prepared_statements.should be_false
      driver.pool_options(HTTP::Params.parse("")).retry_attempts.should eq(0)
      expect_raises(CrystalClick::DBUnsupportedError) do
        driver.connection_options(HTTP::Params.parse("prepared_statements=true"))
      end
      expect_raises(CrystalClick::DBUnsupportedError) do
        driver.pool_options(HTTP::Params.parse("retry_attempts=1"))
      end
      expect_raises(CrystalClick::DBUnsupportedError) do
        driver.pool_options(HTTP::Params.parse("max_pool_size=0"))
      end
      driver.pool_options(HTTP::Params.parse("")).max_pool_size.should eq(4)
    end

    it "rejects unsupported operations without a server" do
      DB.open("crystalclick://localhost/default?initial_pool_size=0&max_pool_size=1") do |db|
        expect_raises(CrystalClick::DBUnsupportedError) { db.transaction { } }
        expect_raises(CrystalClick::DBUnsupportedError) { db.prepared.query("SELECT 1") }
        expect_raises(CrystalClick::DBUnsupportedError) { db.exec("INSERT INTO t VALUES (1)") }
        expect_raises(CrystalClick::DBUnsupportedError) { db.query("SELECT 1", 1) }
      end
    end

    it "validates the scheme and hides the connection identity" do
      driver = CrystalClick::DBDriver.new
      expect_raises(CrystalClick::DBUnsupportedError) { driver.connection_builder(URI.parse("other://localhost/db")) }
      expect_raises(CrystalClick::DBUnsupportedError) { driver.connection_builder(URI.parse("crystalclick://localhost/db/x")) }
      builder = driver.connection_builder(URI.parse("crystalclicks://private-host/default"))
      builder.inspect.should_not contain("private")
      builder.inspect.should contain("tls=true")
      connection = builder.build
      connection.close
      expect_raises(DB::Error, "connection closed") { connection.as(CrystalClick::DBConnection).select("SELECT 1") }
    end

    it "preserves scalar values and rejects lossy unsigned integers" do
      CrystalClick::DBRows.convert(255_u8).should eq(255_i64)
      CrystalClick::DBRows.convert(nil).should be_nil
      CrystalClick::DBRows.convert("a").should eq("a")
      expect_raises(CrystalClick::DBUnsupportedError) { CrystalClick::DBRows.convert(UInt64::MAX) }
    end
  end
{% end %}
