module HTTP3
  class Client
    # :nodoc:
    #
    # The body of a request, which may have to be sent more than once.
    class RequestBody
      getter io : IO?
      # Nil if it is not known, or there is no body.
      getter size : Int64?
      # Whether something was read.
      property? touched = false

      @start = 0_i64

      # Raises `ArgumentError` if the request has an invalid `Content-Length`.
      def initialize(request : HTTP::Request)
        io = @io = request.body
        if io.is_a?(IO::Memory)
          @start = io.pos.to_i64
          @size = io.size.to_i64 - @start
        end
        if length = request.content_length
          @size ||= length if io
          raise ArgumentError.new("Content-Length is #{length}, but the body has #{@size || 0} bytes") if length != (@size || 0)
        elsif @size
          request.content_length = @size.as(Int64)
        elsif io.nil? && request.method.in?("POST", "PUT", "PATCH")
          request.content_length = 0_i64
        end
      end

      # Whether it can be sent without another fiber.
      def small?(limit : Int) : Bool
        @io.is_a?(IO::Memory) && (@size || 0) <= limit
      end

      # Whether reading it may have to wait for something else to happen.
      def may_block? : Bool
        case io = @io
        when IO::Memory then false
        when File       then !io.info.type.file?
        else                 true
        end
      end

      # Prepares to send it again. Returns false if that is not possible.
      def rewind : Bool
        return true unless touched?
        return false unless (io = @io).is_a?(IO::Memory)
        io.pos = @start
        @touched = false
        true
      end
    end
  end
end
