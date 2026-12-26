require "json"
require "set"
require "./errors"

module CrystalClick
  # A bounded representation of either a fresh EXPLAIN or a recorded query plan.
  # IDs and edges belong only to the source of this graph.
  class PlanGraph
    MAX_BYTES       = 4_194_304
    MAX_JSON_DEPTH  =       160
    MAX_JSON_VALUES =   100_000
    MAX_DEPTH       =        64
    MAX_NODES       =      4096
    MAX_EDGES       =     16384
    MAX_ID_BYTES    =      1024

    # The input exceeds a graph limit or violates the expected plan schema,
    # including duplicate IDs, missing edges, cycles or unreachable nodes.
    class Invalid < Error
    end

    # One plan node. Its ID and child IDs have meaning only in this graph.
    class Node
      # Graph-local identifier.
      getter id : String
      # ClickHouse plan node type.
      getter name : String
      # Optional source description, which can contain expressions.
      getter description : String?

      # :nodoc:
      def initialize(@id, @name, @description, @children : Array(String),
                     @details : JSON::Any, @statistics : JSON::Any?)
      end

      # Return a copy of the child IDs in source order.
      def children : Array(String)
        @children.dup
      end

      # Explicit access can expose query expressions and other sensitive data.
      def details : JSON::Any
        @details.clone
      end

      # Return a copy of recorded statistics when the source supplied them.
      # Fresh EXPLAIN nodes do not populate this field.
      def statistics : JSON::Any?
        @statistics.try(&.clone)
      end

      # Omit expressions and measurements from diagnostic output.
      def inspect(io : IO) : Nil
        io << "CrystalClick::PlanGraph::Node"
      end

      # :nodoc:
      def each_child(& : String ->) : Nil
        @children.each { |child| yield child }
      end
    end

    # :fresh for a new EXPLAIN or :recorded for a query-log plan.
    getter source : Symbol
    # Original input document. It may contain SQL expressions.
    getter raw : String

    private def initialize(@raw, @source, @details : JSON::Any,
                           @nodes : Array(Node), @roots : Array(String))
    end

    # Return the validated nodes in source traversal or record order.
    # Changing the returned array does not change the graph.
    def nodes : Array(Node)
      @nodes.dup
    end

    # Return the IDs of the graph's roots in source order.
    def roots : Array(String)
      @roots.dup
    end

    # The complete source document, including fields not understood here.
    # Access is explicit because plans can contain SQL expressions.
    def details : JSON::Any
      @details.clone
    end

    # Identify the supported input schema selected by the parser.
    def schema : String
      @source == :fresh ? "explain-plan-json" : "query-log-plan-v1"
    end

    # Show the source and node count without reproducing plan text.
    def inspect(io : IO) : Nil
      io << "CrystalClick::PlanGraph(" << @source << ", nodes=" << @nodes.size << ")"
    end

    # Parse a fresh EXPLAIN PLAN JSON document. Reject invalid or oversized
    # documents with Invalid. Raw plan data may contain SQL expressions.
    def self.fresh(raw : String) : self
      document = Reader.new(raw).read
      builder = Builder.new
      roots = builder.fresh(document)
      builder.validate(roots)
      new(raw, :fresh, document, builder.nodes, roots)
    end

    # Parse the supported version of a query-log plan. IDs must use one
    # consistent representation and all nodes must be reachable from the root.
    def self.recorded(raw : String) : self
      document = Reader.new(raw).read
      builder = Builder.new
      roots = builder.recorded(document)
      builder.validate(roots)
      new(raw, :recorded, document, builder.nodes, roots)
    end

    # Read with explicit limits and reject duplicate object keys. The standard
    # JSON::Any parser otherwise silently accepts the last value for a key.
    private class Reader
      @values = 0

      def initialize(@raw : String)
      end

      def read : JSON::Any
        raise Invalid.new("plan exceeds byte limit") if @raw.bytesize > MAX_BYTES
        pull = JSON::PullParser.new(@raw)
        pull.max_nesting = MAX_JSON_DEPTH
        value = read_value(pull, 0)
        raise Invalid.new("trailing plan data") unless pull.kind.eof?
        value
      rescue ex : JSON::ParseException | OverflowError | ArgumentError
        # Parser messages can contain input fragments.
        raise Invalid.new("invalid plan JSON")
      end

      private def read_value(pull : JSON::PullParser, depth : Int32) : JSON::Any
        @values += 1
        raise Invalid.new("plan exceeds JSON value limit") if @values > MAX_JSON_VALUES
        raise Invalid.new("plan exceeds JSON depth limit") if depth > MAX_JSON_DEPTH

        case pull.kind
        when .null?
          JSON::Any.new(pull.read_null)
        when .bool?
          JSON::Any.new(pull.read_bool)
        when .int?
          JSON::Any.new(pull.read_int)
        when .float?
          value = pull.read_float
          raise Invalid.new("invalid plan number") unless value.finite?
          JSON::Any.new(value)
        when .string?
          JSON::Any.new(pull.read_string)
        when .begin_array?
          values = [] of JSON::Any
          pull.read_array { values << read_value(pull, depth + 1) }
          JSON::Any.new(values)
        when .begin_object?
          values = {} of String => JSON::Any
          pull.read_object do |key|
            raise Invalid.new("duplicate plan JSON key") if values.has_key?(key)
            values[key] = read_value(pull, depth + 1)
          end
          JSON::Any.new(values)
        else
          raise Invalid.new("invalid plan JSON")
        end
      end
    end

    private class Builder
      getter nodes = [] of Node
      @by_id = {} of String => Node
      @edge_count = 0
      @recorded_id_kind : Symbol? = nil

      def fresh(document : JSON::Any) : Array(String)
        wrappers = document.as_a? || raise Invalid.new("expected EXPLAIN array")
        raise Invalid.new("empty EXPLAIN") if wrappers.empty?
        raise Invalid.new("plan exceeds node limit") if wrappers.size > MAX_NODES
        wrappers.map do |wrapper|
          map = wrapper.as_h? || raise Invalid.new("invalid EXPLAIN entry")
          plan = map["Plan"]? || raise Invalid.new("missing EXPLAIN plan")
          add_fresh(plan, 1)
        end
      end

      def recorded(document : JSON::Any) : Array(String)
        map = document.as_h? || raise Invalid.new("expected recorded plan object")
        version = map["Version"]?.try(&.as_i64?)
        raise Invalid.new("unsupported recorded plan version") unless version == 1
        root = recorded_id(map["Root"]? || raise Invalid.new("missing recorded root"))
        entries = map["Nodes"]?.try(&.as_a?) || raise Invalid.new("missing recorded nodes")
        raise Invalid.new("empty recorded nodes") if entries.empty?
        raise Invalid.new("plan exceeds node limit") if entries.size > MAX_NODES
        entries.each do |entry|
          obj = entry.as_h? || raise Invalid.new("invalid recorded node")
          id = recorded_id(obj["NodeId"]? || raise Invalid.new("missing node ID"))
          name = required_string(obj["NodeType"]?, "invalid node type")
          description = optional_string(obj["Description"]?)
          children = obj["Children"]?.try(&.as_a?) || raise Invalid.new("invalid recorded children")
          ids = children.map { |child| recorded_id(child) }
          statistics = obj["Statistics"]?
          if statistics && !statistics.raw.nil? && !statistics.as_h?
            raise Invalid.new("invalid recorded statistics")
          end
          statistics = nil if statistics && statistics.raw.nil?
          add(Node.new(id, name, description, ids, entry, statistics))
        end
        [root]
      end

      private def add_fresh(value : JSON::Any, depth : Int32) : String
        raise Invalid.new("plan exceeds depth limit") if depth > MAX_DEPTH
        obj = value.as_h? || raise Invalid.new("invalid EXPLAIN node")
        id = checked_id(required_string(obj["Node Id"]?, "invalid node ID"))
        name = required_string(obj["Node Type"]?, "invalid node type")
        description = optional_string(obj["Description"]?)
        children = if plans = obj["Plans"]?
                     plans.as_a? || raise Invalid.new("invalid EXPLAIN children")
                   else
                     [] of JSON::Any
                   end
        ids = children.map do |child|
          child_obj = child.as_h? || raise Invalid.new("invalid EXPLAIN child")
          checked_id(required_string(child_obj["Node Id"]?, "invalid node ID"))
        end
        # The child trees are available through the graph and the full document.
        fields = obj.reject { |key, _| key == "Plans" }
        add(Node.new(id, name, description, ids, JSON::Any.new(fields), nil))
        children.each { |child| add_fresh(child, depth + 1) }
        id
      end

      private def required_string(value : JSON::Any?, message : String) : String
        str = value.try(&.as_s?) || raise Invalid.new(message)
        raise Invalid.new(message) if str.empty?
        str
      end

      private def optional_string(value : JSON::Any?) : String?
        return nil if value.nil? || value.raw.nil?
        value.as_s? || raise Invalid.new("invalid node description")
      end

      private def checked_id(id : String) : String
        raise Invalid.new("invalid node ID") if id.empty? || id.bytesize > MAX_ID_BYTES
        id
      end

      private def recorded_id(value : JSON::Any) : String
        if str = value.as_s?
          kind = :string
          id = str
        elsif number = value.as_i64?
          kind = :integer
          id = number.to_s
        else
          raise Invalid.new("invalid node ID")
        end
        if previous = @recorded_id_kind
          raise Invalid.new("inconsistent node ID types") unless previous == kind
        else
          @recorded_id_kind = kind
        end
        checked_id(id)
      end

      private def add(node : Node) : Nil
        raise Invalid.new("plan exceeds node limit") if @nodes.size >= MAX_NODES
        raise Invalid.new("duplicate plan node") if @by_id.has_key?(node.id)
        seen = Set(String).new
        node.each_child do |child|
          raise Invalid.new("duplicate plan edge") unless seen.add?(child)
          @edge_count += 1
          raise Invalid.new("plan exceeds edge limit") if @edge_count > MAX_EDGES
        end
        @by_id[node.id] = node
        @nodes << node
      end

      def validate(roots : Array(String)) : Nil
        visiting = Set(String).new
        heights = {} of String => Int32
        roots.each { |root| visit(root, 1, visiting, heights) }
        raise Invalid.new("unreachable plan node") unless heights.size == @nodes.size
      end

      # Memoize subtree height so a shared child cannot hide an over-deep path.
      private def visit(id : String, depth : Int32, visiting : Set(String),
                        heights : Hash(String, Int32)) : Int32
        raise Invalid.new("plan exceeds depth limit") if depth > MAX_DEPTH
        if height = heights[id]?
          raise Invalid.new("plan exceeds depth limit") if depth + height - 1 > MAX_DEPTH
          return height
        end
        raise Invalid.new("cycle in plan") unless visiting.add?(id)
        node = @by_id[id]? || raise Invalid.new("missing plan node")
        height = 1
        node.each_child do |child|
          height = Math.max(height, 1 + visit(child, depth + 1, visiting, heights))
        end
        visiting.delete(id)
        heights[id] = height
        height
      end
    end
  end
end
