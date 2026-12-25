require "./error"

module HTTP3
  # The body of a request exceeds `Config#max_request_body_size`. If a handler
  # does not rescue it, the client gets the status 413.
  class BodyTooLargeError < Error
    def initialize(limit : Int64)
      super("The request body exceeds #{limit} bytes")
    end
  end
end
