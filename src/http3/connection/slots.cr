module HTTP3
  # :nodoc:
  #
  # Runs a limited number of tasks at a time, in pooled fibers. Others can wait,
  # by default as many.
  class Slots
    MAX_IDLE_WORKERS = 32
    IDLE_TIMEOUT     = 1.second

    @mutex = Sync::Mutex.new
    @running = 0
    # How many can wait.
    property waiting_limit : Int32
    @waiting = Deque(->).new
    @idle_workers = [] of Channel(Proc(Nil)?)
    @closed = false
    @max_idle : Int32

    def initialize(@limit : Int32)
      @waiting_limit = @limit
      @max_idle = Math.min(@limit, MAX_IDLE_WORKERS)
    end

    # Runs the block now or later. Returns false, and never runs it, if there are
    # too many. The block must not raise.
    def take(&task : ->) : Bool
      worker_ch : Channel(Proc(Nil)?)? = nil
      should_spawn = false

      @mutex.synchronize do
        if @running < @limit
          @running += 1
          if ch = @idle_workers.pop?
            worker_ch = ch
          else
            should_spawn = true
          end
        else
          return false if @waiting.size >= @waiting_limit
          @waiting.push(task)
        end
      end

      if ch = worker_ch
        ch.send(task)
      elsif should_spawn
        spawn(name: "HTTP3 request") { work(task) }
      end
      true
    end

    # Releases any parked idle worker fibers when the connection ends.
    def close : Nil
      workers = @mutex.synchronize do
        @closed = true
        list = @idle_workers.dup
        @idle_workers.clear
        list
      end
      workers.each { |channel| channel.send(nil) rescue nil }
    end

    private def work(task : ->) : Nil
      ch : Channel(Proc(Nil)?)? = nil
      loop do
        while task
          begin
            task.call
          rescue error
            Log.error(exception: error) { "Unhandled exception in HTTP3 request slot" }
          end
          task = @mutex.synchronize do
            if next_task = @waiting.shift?
              next_task
            else
              @running -= 1
              if !@closed && @idle_workers.size < @max_idle
                ch ||= Channel(Proc(Nil)?).new(1)
                @idle_workers << ch
              else
                ch = nil
              end
              nil
            end
          end
        end

        break unless wait_ch = ch
        select
        when task = wait_ch.receive?
          break if task.nil?
        when timeout(IDLE_TIMEOUT)
          removed = @mutex.synchronize do
            if idx = @idle_workers.index(wait_ch)
              @idle_workers.delete_at(idx)
              true
            else
              false
            end
          end
          if removed
            break
          else
            # Another fiber already popped wait_ch and is sending a task to it.
            task = wait_ch.receive?
            break if task.nil?
          end
        end
      end
    end
  end
end
