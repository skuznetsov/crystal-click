require "spec"
require "../../src/crystal-click/client"

module CrystalClick
  describe QueryRequest do
    it "keeps SQL and detached parameters separate and hides values from inspection" do
      db = Client.new
      sql = "SELECT {a:Array(UInt8)}, {s:String}, {max_threads:UInt64}, {a:Array(UInt8)}"
      a = Bytes[1, 255]
      q = db.request(sql, params: {a: a, s: "private'\0\\", max_threads: UInt64::MAX})
      a.fill(0)
      q.parameters.clear
      q.sql.should eq(sql)
      q.parameters.should eq([{"a", "'[1,255]'"}, {"s", "'private\\\\x27\\\\x00\\\\x5c'"},
                              {"max_threads", "'18446744073709551615'"}])
      q.inspect.should_not contain("private")
      q.inspect.should_not contain("SELECT")
      db.request("SELECT 1").parameterized?.should be_false
      db.close
    end

    it "skips comments, quoted identifiers, doubled quotes, escaped quotes and heredocs" do
      sql = <<-SQL
        SELECT 'x''{a:UInt8}', 'x\\'{b:UInt8}', "{c:UInt8}", `{d:UInt8}`,
          $t$ {e:UInt8}$t$, $$ {f:UInt8}$$, -- {g:UInt8}
          /* {h:UInt8} /* {i:UInt8} */ */ {v: Map(String,UInt64)} # {j:UInt8}
        SQL
      q = QueryRequest.new(sql, {v: [{"x", 5_u64}, {"x", 6_u64}]})
      q.parameters.should eq([{"v", "'{\\'x\\':5,\\'x\\':6}'"}])
    end

    it "preserves optional values and distinguishes escaped text from a genuine NULL" do
      [nil, "\\N", ""].each do |value|
        q = QueryRequest.new("SELECT {v:Nullable(String)}", {v: value})
        expected = value.nil? ? "'\\\\N'" : (value.empty? ? "''" : "'\\\\x5cN'")
        q.parameters.should eq([{"v", expected}])
      end
      QueryRequest.new("SELECT {v:String}", {v: Bytes[0, 255]}).parameters.should eq([{"v", "'\\\\x00\\\\xff'"}])
    end

    it "rejects missing, unused, ambiguous, malformed and non-value parameters locally" do
      db = Client.new
      expect_raises(ParameterError, /missing/) { QueryRequest.new("SELECT {x:UInt64}") }
      expect_raises(ParameterError, /missing/) { db.request("SELECT {x:UInt64}") }
      expect_raises(ParameterError, /unused/) { db.request("SELECT '{x:UInt64}'", params: {x: 1_u64}) }
      ["{x:UInt8}, {x:UInt64}", "{x:Identifier}", "{x:UInt 8}", "{x:Date}", "{x:UInt8", "{x}", "{1:UInt8}",
       "{_request_body:String}", "'{x:UInt8}", "/* {x:UInt8}", "$t$ {x:UInt8}"].each do |expr|
        expect_raises(ParameterError) { db.request("SELECT #{expr}", params: {x: 1_u8}) }
      end
      db.close
    end

    it "refuses implicit conversions, unsupported values, non-finite floats and oversized input" do
      expect_raises(ParameterError) { QueryRequest.new("SELECT {x:UInt64}", {x: 1_u8}) }
      expect_raises(ParameterError) { QueryRequest.new("SELECT {x:UInt8}", {x: nil}) }
      expect_raises(ParameterError) { QueryRequest.new("SELECT {x:Bool}", {x: 1_u8}) }
      expect_raises(ParameterError) { QueryRequest.new("SELECT {x:Float64}", {x: UInt64::MAX}) }
      expect_raises(ParameterError) { QueryRequest.new("SELECT {x:Float64}", {x: Float64::INFINITY}) }
      expect_raises(ParameterError) { QueryRequest.new("SELECT {x:Float32}", {x: Float32::NAN}) }
      expect_raises(ParameterError) { QueryRequest.new("SELECT {x:String}", {x: Time.utc}) }
      expect_raises(ParameterError, /budget/) { QueryRequest.new("SELECT {x:String}", {x: "\0" * 220_000}) }
      expect_raises(ParameterError, /budget/) do
        QueryRequest.new("SELECT {x:String}, {y:String}", {x: "x" * 525_000, y: "y" * 525_000})
      end
    end
  end
end
