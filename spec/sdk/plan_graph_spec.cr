require "spec"
require "../../src/crystal-click/internal/plan_graph"

module CrystalClick
  describe PlanGraph do
    it "parses the nested EXPLAIN shape in source order and retains unknown details" do
      raw = %([{"Plan":{"Node Type":"Join","Node Id":"Join_4","Description":"private description","New Field":{"x":[1]},"Plans":[{"Node Type":"Read","Node Id":"Read_0"},{"Node Type":"Read","Node Id":"Read_1"}]},"Extra":true}])
      graph = PlanGraph.fresh(raw)
      graph.source.should eq(:fresh)
      graph.schema.should eq("explain-plan-json")
      graph.raw.should eq(raw)
      graph.roots.should eq(["Join_4"])
      graph.nodes.map(&.id).should eq(["Join_4", "Read_0", "Read_1"])
      node = graph.nodes.first
      node.name.should eq("Join")
      node.description.should eq("private description")
      node.children.should eq(["Read_0", "Read_1"])
      node.details["New Field"]["x"][0].as_i.should eq(1)
      graph.details[0]["Extra"].as_bool.should be_true
      node.statistics.should be_nil
      graph.inspect.should_not contain("private")
      node.inspect.should_not contain("private")
    end

    it "parses the distinct recorded shape using its explicit root and measured statistics" do
      raw = %({"Version":1,"Root":"Expression_7","ExecutionTimeNs":100,"MaxThreads":2,"Output":["private"],"Nodes":[{"NodeId":"Read_0","NodeType":"ReadFromSystemNumbers","Children":[],"Details":["Output: number"],"Statistics":{"IO":{"OutputRows":32},"Stages":[{"WallClockTimeNs":15}]}},{"NodeId":"Expression_7","NodeType":"Expression","Children":["Read_0"],"Description":"project","Future":{"v":5}}]})
      graph = PlanGraph.recorded(raw)
      graph.source.should eq(:recorded)
      graph.schema.should eq("query-log-plan-v1")
      graph.roots.should eq(["Expression_7"])
      graph.nodes.map(&.id).should eq(["Read_0", "Expression_7"])
      graph.nodes.first.statistics.not_nil!["IO"]["OutputRows"].as_i.should eq(32)
      graph.nodes.last.details["Future"]["v"].as_i.should eq(5)
      graph.details["ExecutionTimeNs"].as_i.should eq(100)
      graph.inspect.should_not contain("private")
      graph.nodes.first.inspect.should_not contain("number")
    end

    it "returns detached graph collections and JSON details" do
      graph = PlanGraph.fresh(%([{"Plan":{"Node Type":"Root","Node Id":"r","Plans":[{"Node Type":"Leaf","Node Id":"l"}],"Extra":{"x":[1]}}}]))
      graph.nodes.clear
      graph.roots.clear
      node = graph.nodes.first
      node.children.clear
      node.details["Extra"]["x"].as_a.clear
      graph.details.as_a.clear
      graph.nodes.size.should eq(2)
      graph.roots.should eq(["r"])
      node.children.should eq(["l"])
      node.details["Extra"]["x"].as_a.size.should eq(1)
      graph.details.as_a.size.should eq(1)
    end

    it "rejects wrong schemas, missing capture, malformed values and trailing JSON" do
      ["", "{}", "[]", "[{}]", "null", %([{"Plan":null}]),
       %([{"Plan":{"Node Type":"Read"}}]), %([{"Plan":{"Node Type":"Read","Node Id":"x","Plans":null}}]),
       %([{"Plan":{"Node Type":3,"Node Id":"x"}}]), %([{"Plan":{"Node Type":"Read","Node Id":"x","Description":7}}]),
       %([{"Plan":{"Node Type":"Read","Node Id":"x"}}]) + " {}"].each do |raw|
        expect_raises(PlanGraph::Invalid) { PlanGraph.fresh(raw) }
      end
      ["{}", "[]", "null", %({"Version":2,"Root":"r","Nodes":[]}),
       %({"Version":1,"Root":"r","Nodes":[{"NodeId":"r","NodeType":"Read"}]}),
       %({"Version":1,"Root":"r","Nodes":[{"NodeId":"r","NodeType":"Read","Children":null}]})].each do |raw|
        expect_raises(PlanGraph::Invalid) { PlanGraph.recorded(raw) }
      end
    end

    it "rejects duplicate JSON keys and duplicate node or edge identities" do
      expect_raises(PlanGraph::Invalid) do
        PlanGraph.fresh(%([{"Plan":{"Node Type":"Read","Node Id":"x","Node Id":"y"}}]))
      end
      expect_raises(PlanGraph::Invalid) do
        PlanGraph.fresh(%([{"Plan":{"Node Type":"Root","Node Id":"r","Plans":[{"Node Type":"Read","Node Id":"x"},{"Node Type":"Read","Node Id":"x"}]}}]))
      end
      expect_raises(PlanGraph::Invalid) do
        PlanGraph.recorded(%({"Version":1,"Root":"r","Nodes":[{"NodeId":"r","NodeType":"Root","Children":["x","x"]},{"NodeId":"x","NodeType":"Read","Children":[]}]}))
      end
    end

    it "rejects missing references, cycles and unreachable recorded nodes" do
      [
        %({"Version":1,"Root":"missing","Nodes":[{"NodeId":"r","NodeType":"Root","Children":[]}]}),
        %({"Version":1,"Root":"r","Nodes":[{"NodeId":"r","NodeType":"Root","Children":["missing"]}]}),
        %({"Version":1,"Root":"r","Nodes":[{"NodeId":"r","NodeType":"Root","Children":["r"]}]}),
        %({"Version":1,"Root":"r","Nodes":[{"NodeId":"r","NodeType":"Root","Children":["x"]},{"NodeId":"x","NodeType":"Read","Children":["r"]}]}),
        %({"Version":1,"Root":"r","Nodes":[{"NodeId":"r","NodeType":"Root","Children":[]},{"NodeId":"x","NodeType":"Read","Children":[]}]}),
      ].each do |raw|
        expect_raises(PlanGraph::Invalid) { PlanGraph.recorded(raw) }
      end
    end

    it "accepts shared children without manufacturing extra nodes" do
      graph = PlanGraph.recorded(%({"Version":1,"Root":"r","Nodes":[{"NodeId":"r","NodeType":"Join","Children":["a","b"]},{"NodeId":"a","NodeType":"A","Children":["x"]},{"NodeId":"b","NodeType":"B","Children":["x"]},{"NodeId":"x","NodeType":"Read","Children":[]}]}))
      graph.nodes.size.should eq(4)
      graph.nodes[1].children.should eq(["x"])
      graph.nodes[2].children.should eq(["x"])
    end

    it "enforces byte, JSON nesting, plan depth and node count budgets" do
      expect_raises(PlanGraph::Invalid) { PlanGraph.fresh(" " * (PlanGraph::MAX_BYTES + 1)) }
      nested = %([{"Plan":{"Node Type":"Read","Node Id":"r","Extra":) + "[" * (PlanGraph::MAX_JSON_DEPTH + 1) + "0" + "]" * (PlanGraph::MAX_JSON_DEPTH + 1) + "}}]"
      expect_raises(PlanGraph::Invalid) { PlanGraph.fresh(nested) }
      count = PlanGraph::MAX_DEPTH + 1
      chain = (0...count).map do |i|
        %({"NodeId":"n#{i}","NodeType":"Step","Children":) + (i + 1 < count ? %(["n#{i + 1}"]}) : "[]}")
      end.join(",")
      expect_raises(PlanGraph::Invalid) { PlanGraph.recorded(%({"Version":1,"Root":"n0","Nodes":[#{chain}]})) }
      many = (0..PlanGraph::MAX_NODES).map { |i| %({"NodeId":"n#{i}","NodeType":"Step","Children":[]}) }.join(",")
      expect_raises(PlanGraph::Invalid) { PlanGraph.recorded(%({"Version":1,"Root":"n0","Nodes":[#{many}]})) }
    end

    it "enforces edge and JSON value budgets even on shallow documents" do
      nodes = (0..128).map do |i|
        children = (i + 1..128).map { |j| %("n#{j}") }.join(",")
        %({"NodeId":"n#{i}","NodeType":"Step","Children":[#{children}]})
      end.join(",")
      # Add enough distinct edges to exceed the limit without exceeding depth.
      extra = (129..260).map do |i|
        children = (i + 1..260).map { |j| %("n#{j}") }.join(",")
        %({"NodeId":"n#{i}","NodeType":"Step","Children":[#{children}]})
      end.join(",")
      expect_raises(PlanGraph::Invalid) do
        PlanGraph.recorded(%({"Version":1,"Root":"n0","Nodes":[#{nodes},#{extra}]}))
      end
      values = "0," * PlanGraph::MAX_JSON_VALUES + "0"
      expect_raises(PlanGraph::Invalid) do
        PlanGraph.fresh(%([{"Plan":{"Node Type":"Read","Node Id":"r","Extra":[#{values}]}}]))
      end
    end

    it "checks the longest path through a shared child" do
      # The short route visits the shared tail before the longer route.
      tail = (0...PlanGraph::MAX_DEPTH).map do |i|
        children = i + 1 < PlanGraph::MAX_DEPTH ? %(["t#{i + 1}"]) : "[]"
        %({"NodeId":"t#{i}","NodeType":"Step","Children":#{children}})
      end
      raw = %({"Version":1,"Root":"r","Nodes":[{"NodeId":"r","NodeType":"Root","Children":["t1","a"]},{"NodeId":"a","NodeType":"Step","Children":["t0"]},#{tail.join(",")}]})
      expect_raises(PlanGraph::Invalid) { PlanGraph.recorded(raw) }
    end

    it "keeps numeric recorded IDs consistent and treats numeric values exactly" do
      raw = %({"Version":1,"Root":2,"Nodes":[{"NodeId":2,"NodeType":"Root","Children":[1]},{"NodeId":1,"NodeType":"Read","Children":[]}]})
      graph = PlanGraph.recorded(raw)
      graph.roots.should eq(["2"])
      graph.nodes.first.children.should eq(["1"])
      expect_raises(PlanGraph::Invalid) do
        PlanGraph.recorded(raw.sub(%("Children":[1]), %("Children":["1"])))
      end
      expect_raises(PlanGraph::Invalid) do
        PlanGraph.fresh(%([{"Plan":{"Node Type":"Read","Node Id":"r","Extra":1e999}}]))
      end
    end

    it "never includes raw sensitive values in errors" do
      begin
        PlanGraph.recorded(%({"private":"secret","Nodes":[}))
        fail "expected invalid"
      rescue ex : PlanGraph::Invalid
        ex.message.not_nil!.should_not contain("secret")
      end
    end
  end
end
