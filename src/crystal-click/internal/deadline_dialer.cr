require "socket"
{% if !flag?(:without_mt) && (!flag?(:preview_mt) || flag?(:execution_context)) %}
  require "fiber/execution_context"
{% end %}

module CrystalClick
  # :nodoc:
  # DNS may block inside the platform resolver. Isolate it from the caller's
  # scheduler and retain its slot until the actual lookup returns.
  class DeadlineDialer
    RESOLVER_LIMIT = 8
    alias Resolver = Proc(String, Int32, Array(Socket::Addrinfo))
    alias Connector = Proc(Socket::Addrinfo, Time::Span, TCPSocket)

    @@lock = Mutex.new
    @@resolvers = 0
    @@available = Channel(Nil).new

    def self.resolver_count : Int32
      @@lock.synchronize { @@resolvers }
    end

    def self.reserve(deadline : Time::Instant, stop : Channel(Nil)) : Nil
      loop do
        signal = @@lock.synchronize do
          if @@resolvers < RESOLVER_LIMIT
            @@resolvers += 1
            return
          end
          @@available
        end
        remaining = deadline - Time.instant
        raise IO::TimeoutError.new("connection deadline exceeded") unless remaining > Time::Span.zero
        select
        when signal.receive?
        when stop.receive? then raise IO::TimeoutError.new("connection interrupted")
        when timeout(remaining) then raise IO::TimeoutError.new("connection deadline exceeded")
        end
      end
    end

    def self.release : Nil
      @@lock.synchronize do
        @@resolvers -= 1
        @@available.close
        @@available = Channel(Nil).new
      end
    end

    def initialize(@resolver : Resolver? = nil, @connector : Connector? = nil)
    end

    # Returns a connected socket within one monotonic budget covering resolution
    # and all address attempts. A closed stop channel interrupts the wait.
    def dial(host : String, port : Int32, budget : Time::Span, stop : Channel(Nil)? = nil) : TCPSocket
      deadline = Time.instant + budget
      stop ||= Channel(Nil).new
      check(deadline, stop)
      addresses = resolve(host, port, deadline, stop)
      raise IO::Error.new("no TCP addresses") if addresses.empty?
      last_error = nil
      addresses.each_with_index do |address, index|
        check(deadline, stop)
        remaining = deadline - Time.instant
        # Reserve a share of the remaining budget for each later address.
        slice = remaining / (addresses.size - index)
        begin
          socket = if connector = @connector
                     connector.call(address.as(Socket::Addrinfo), slice)
                   else
                     connect(address, slice, stop)
                   end
          begin
            check(deadline, stop)
          rescue ex
            socket.close
            raise ex
          end
          return socket
        rescue ex : IO::Error | Socket::Error
          last_error = ex
        end
      end
      check(deadline, stop)
      raise last_error || IO::Error.new("TCP connection failed")
    end

    private def check(deadline : Time::Instant, stop : Channel(Nil)) : Nil
      select
      when stop.receive?
        raise IO::TimeoutError.new("connection interrupted")
      else
      end
      raise IO::TimeoutError.new("connection deadline exceeded") if Time.instant >= deadline
    end

    private def resolve(host : String, port : Int32, deadline : Time::Instant, stop : Channel(Nil)) : Array(Socket::Addrinfo | Socket::IPAddress)
      # IPAddress parses literals locally and never calls the system resolver.
      # Zone names need interface lookup, so leave those to the isolated path.
      if !@resolver && !host.includes?('%') && (host.includes?(':') || host.matches?(/\A[0-9.]+\z/))
        begin
          return [Socket::IPAddress.new(host, port)] of Socket::Addrinfo | Socket::IPAddress
        rescue Socket::Error
          # An invalid literal may still be a valid DNS name.
        end
      end
      {% if !flag?(:without_mt) && (!flag?(:preview_mt) || flag?(:execution_context)) %}
        result = Channel(Array(Socket::Addrinfo) | Exception).new(1)
        resolver = @resolver || ->(name : String, number : Int32) { Socket::Addrinfo.tcp(name, number) }
        self.class.reserve(deadline, stop)
        begin
          Fiber::ExecutionContext::Isolated.new("crystal-click-dns") do
            begin
              result.send(resolver.call(host, port))
            rescue ex
              result.send(ex)
            ensure
              DeadlineDialer.release
            end
          end
        rescue ex
          self.class.release
          raise ex
        end
        remaining = deadline - Time.instant
        raise IO::TimeoutError.new("connection deadline exceeded") unless remaining > Time::Span.zero
        value = select
        when received = result.receive then received
        when stop.receive? then raise IO::TimeoutError.new("connection interrupted")
        when timeout(remaining) then raise IO::TimeoutError.new("connection deadline exceeded")
        end
        check(deadline, stop)
        raise value if value.is_a?(Exception)
        value.map { |address| address.as(Socket::Addrinfo | Socket::IPAddress) }
      {% else %}
        # This build cannot isolate a blocking system resolver safely.
        raise IO::Error.new("bounded DNS requires Crystal execution contexts")
      {% end %}
    end

    private def connect(address : Socket::Addrinfo | Socket::IPAddress, budget : Time::Span, stop : Channel(Nil)) : TCPSocket
      socket = TCPSocket.new(family: address.family)
      done = Channel(Nil).new
      spawn do
        select
        when done.receive?
        when stop.receive?
          begin
            socket.close
          rescue IO::Error
          end
        end
      end
      begin
        socket.connect(address, timeout: budget)
        # Crystal 1.21 on macOS can return from a refused IPv6 connect
        # without raising. Verify the peer before accepting this socket so
        # the next address is tried while the request is still unsent.
        socket.remote_address
        socket
      rescue ex
        socket.close
        raise ex
      ensure
        done.close
      end
    end
  end
end
