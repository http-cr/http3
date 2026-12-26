module HTTP3
  # :nodoc:
  #
  # Runs a limited number of tasks at a time, in fibers. Others can wait, by default as
  # many.
  class Slots
    @mutex = Sync::Mutex.new
    @running = 0
    # How many can wait.
    property waiting_limit : Int32
    @waiting = Deque(->).new

    def initialize(@limit : Int32)
      @waiting_limit = @limit
    end

    # Runs the block now or later. Returns false, and never runs it, if there are
    # too many. The block must not raise.
    def take(&task : ->) : Bool
      start = @mutex.synchronize do
        if @running < @limit
          @running += 1
          true
        else
          return false if @waiting.size >= @waiting_limit
          @waiting.push(task)
          false
        end
      end
      spawn(name: "HTTP3 request") { work(task) } if start
      true
    end

    private def work(task : ->) : Nil
      while task
        begin
          task.call
        rescue error
          Log.error(exception: error) { "Unhandled exception in HTTP3 request slot" }
        end
        task = @mutex.synchronize do
          @waiting.shift? || begin
            @running -= 1
            nil
          end
        end
      end
    end
  end
end
