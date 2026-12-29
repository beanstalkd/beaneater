# frozen_string_literal: true

# test/tube_test.rb

require File.expand_path('../test_helper', __FILE__)

describe Beaneater::Tube do
  before do
    @beanstalk = Beaneater.new('localhost')
    @tube = Beaneater::Tube.new(@beanstalk, 'baz')
  end

  describe "for #put" do
    before do
      @time = Time.now.to_i
    end

    it "should insert a job" do
      @tube.put "bar put #{@time}"
      assert_equal "bar put #{@time}", @tube.peek(:ready).body
      assert_equal 120, @tube.peek(:ready).ttr
      assert_equal 65536, @tube.peek(:ready).pri
      assert_equal 0, @tube.peek(:ready).delay
    end

    it "should insert a delayed job" do
      @tube.put "delayed put #{@time}", :delay => 1
      assert_equal "delayed put #{@time}", @tube.peek(:delayed).body
    end

    it "should support custom serializer" do
      Beaneater.configure.job_serializer = lambda { |b| JSON.dump(b) }
      @tube.put({ foo: "bar"})
      assert_equal '{"foo":"bar"}', @tube.peek(:ready).body
    end

    after do
      Beaneater::Connection.any_instance.unstub(:transmit)
      Beaneater.configure.job_serializer = lambda { |b| b }
    end
  end # put

  describe "for #peek" do
    before do
      @time = Time.now.to_i
    end

    it "should peek delayed" do
      @tube.put "foo delay #{@time}", :delay => 1
      assert_equal "foo delay #{@time}", @tube.peek(:delayed).body
    end

    it "should peek ready" do
      @tube.put "foo ready #{@time}", :delay => 0
      assert_equal "foo ready #{@time}", @tube.peek(:ready).body
    end

    it "should peek buried" do
      @tube.put "foo buried #{@time}"
      @tube.reserve.bury

      assert_equal "foo buried #{@time}", @tube.peek(:buried).body
    end

    it "should return nil for empty peek" do
      assert_nil @tube.peek(:buried)
    end

    it "supports valid JSON" do
      json = '{ "foo" : "bar" }'
      @tube.put(json)
      assert_equal 'bar', JSON.parse(@tube.peek(:ready).body)['foo']
    end

    it "supports non valid JSON" do
      json = '{"message":"hi"}'
      @tube.put(json)
      assert_equal 'hi', JSON.parse(@tube.peek(:ready).body)['message']
    end

    it "supports passing crlf through" do
      @tube.put("\r\n")
      assert_equal "\r\n", @tube.peek(:ready).body
    end

    it "supports passing any byte value through" do
      bytes = (0..255).to_a.pack("c*")
      @tube.put(bytes)
      assert_equal bytes, @tube.peek(:ready).body
    end

    it "supports passing characters of more than one byte through" do
      body = "caf\u00e9 \u65e5\u672c\u8a9e"
      @tube.put(body)
      assert_equal body.b, @tube.peek(:ready).body.b
    end

    it "should support custom parser" do
      Beaneater.configure.job_parser = lambda { |b| JSON.parse(b) }
      json = '{"message": "hi: there! this: is a long message"}'
      @tube.put(json)
      assert_equal 'hi: there! this: is a long message', @tube.peek(:ready).body['message']
    end

    it "should keep the connection usable when the custom parser raises" do
      Beaneater.configure.job_parser = lambda { |b| JSON.parse(b) }
      @tube.put('not json')
      socket = @beanstalk.connection.connection
      assert_raises(JSON::ParserError) { @tube.peek(:ready) }
      assert_same socket, @beanstalk.connection.connection
      assert_equal 'baz', @beanstalk.tubes.used.name
    end

    after do
      Beaneater.configure.job_parser = lambda { |b| b }
    end
  end # peek

  describe "for a job_parser that raises on reserve" do
    before do
      Beaneater.configure.job_parser = lambda { |b| JSON.parse(b) }
      @tube = @beanstalk.tubes.find('poison_tube')
      @poison_id = @tube.put('not json', :pri => 1)[:id]
      @tube.put('{"ok":1}', :pri => 2)
      @beanstalk.tubes.watch!('poison_tube')
    end

    after do
      Beaneater.configure.job_parser = lambda { |b| b }
      # The bad job is still reserved by this connection, which clearing the tube can't touch;
      # left alone, it would be released when the socket is collected, into a later test.
      begin
        @beanstalk.connection.transmit("delete #{@poison_id}")
      rescue Beaneater::NotFoundError
        nil
      end
      cleanup_tubes!(['poison_tube'])
    end

    it "should raise the parser's own error from reserve, tagged with the job id" do
      error = assert_raises(JSON::ParserError) { @beanstalk.tubes.reserve(0) }
      assert_kind_of Beaneater::JobParseFailure, error
      assert_equal @poison_id, error.job_id
      assert_nil error.cause # the parser's error had none
      Beaneater.configure.job_parser = lambda { |b| b }
      assert_equal 'reserved', @beanstalk.connection.transmit("stats-job #{error.job_id}")[:body]['state']
    end

    it "should keep the parser's error intact: class, message, backtrace and cause" do
      original = nil
      Beaneater.configure.job_parser = lambda do |b|
        begin
          JSON.parse(b)
        rescue JSON::ParserError => ex
          original = ex
          raise ArgumentError, 'not a job' # its cause is the ParserError
        end
      end
      error = assert_raises(ArgumentError) { @beanstalk.tubes.reserve(0) }
      assert_equal @poison_id, error.job_id
      assert_equal 'not a job', error.message
      assert_same original, error.cause
      assert_operator error.backtrace.first, :include?, 'tube_test.rb'
      refute_nil error.backtrace_locations
    end

    # An exception class that can't be copied on any Ruby (clone calls initialize_copy)
    class UncopyableError < StandardError
      def initialize_copy(_original)
        raise TypeError, "can't copy"
      end
    end

    # An exception class whose #cause is not an exception
    class OddCauseError < StandardError
      def cause
        'not an exception'
      end
    end

    it "should raise the parser's own exception, untagged, when it can't be copied" do
      Beaneater.configure.job_parser = lambda { |b| raise UncopyableError, 'no copies' }
      error = assert_raises(UncopyableError) { @beanstalk.tubes.reserve(0) }
      assert_equal 'no copies', error.message
      refute_kind_of Beaneater::JobParseFailure, error
    end

    it "should raise a frozen exception that can't be copied as it is" do
      frozen = UncopyableError.new('frozen, no copies').freeze
      Beaneater.configure.job_parser = lambda { |b| raise frozen }
      error = assert_raises(UncopyableError) { @beanstalk.tubes.reserve(0) }
      assert_same frozen, error
      assert_nil error.cause
    end

    it "should tag the copy when the exception's cause is not an exception" do
      Beaneater.configure.job_parser = lambda { |b| raise OddCauseError, 'odd' }
      error = assert_raises(OddCauseError) { @beanstalk.tubes.reserve(0) }
      assert_equal @poison_id, error.job_id
    end

    it "should not tag an exception the parser reuses, so a later error carries no old id" do
      shared = JSON::ParserError.new('always this one')
      Beaneater.configure.job_parser = lambda { |b| raise shared }
      error = assert_raises(JSON::ParserError) { @beanstalk.tubes.reserve(0) }
      assert_equal @poison_id, error.job_id
      peeked = assert_raises(JSON::ParserError) { @tube.peek(:ready) } # not a reserve: not tagged
      refute_kind_of Beaneater::JobParseFailure, peeked
      refute_kind_of Beaneater::JobParseFailure, shared
    end

    it "should keep the connection, so the bad job stays reserved and the next job is delivered" do
      socket = @beanstalk.connection.connection
      assert_raises(JSON::ParserError) { @beanstalk.tubes.reserve(0) }
      assert_same socket, @beanstalk.connection.connection
      job = @beanstalk.tubes.reserve(0)
      assert_equal({ 'ok' => 1 }, job.body)
      job.delete
    end

    it "should keep the connection when the raising parser used the same client first" do
      tube = 'poison_tube'
      Beaneater.configure.job_parser = lambda { |b| @beanstalk.connection.transmit("use #{tube}"); JSON.parse(b) }
      socket = @beanstalk.connection.connection
      assert_raises(JSON::ParserError) { @beanstalk.tubes.reserve(0) }
      assert_same socket, @beanstalk.connection.connection
      job = @beanstalk.tubes.reserve(0)
      assert_equal({ 'ok' => 1 }, job.body)
      job.delete
    end
  end # job_parser that raises on reserve

  describe "for #reserve" do
    before do
      @time = Time.now.to_i
      @json = %Q&{ "foo" : "#{@time} bar" }&
      @tube.put @json
    end

    it "should reserve job" do
      @job = @tube.reserve
      assert_equal "#{@time} bar", JSON.parse(@job.body)['foo']
      @job.delete
    end

    it "should reserve job with block" do
      job = nil
      @tube.reserve { |j| job = j; job.delete }
      assert_equal "#{@time} bar", JSON.parse(job.body)['foo']
    end

    it "should support custom parser" do
      Beaneater.configure.job_parser = lambda { |b| JSON.parse(b) }
      @job = @tube.reserve
      assert_equal "#{@time} bar", @job.body['foo']
      @job.delete
    end

    after do
      Beaneater.configure.job_parser = lambda { |b| b }
    end
  end # reserve

  describe "for #pause" do
    before do
      @time = Time.now.to_i
      @tube = Beaneater::Tube.new(@beanstalk, 'bam')
      @tube.put "foo pause #{@time}"
    end

    it "should allow tube pause" do
      assert_equal 0, @tube.stats.pause
      @tube.pause(1)
      assert_equal 1, @tube.stats.pause
    end
  end # pause

  describe "for #stats" do
    before do
      @time = Time.now.to_i
      @tube.put "foo stats #{@time}"
      @stats = @tube.stats
    end

    it "should return total number of jobs in tube" do
      assert_equal 1, @stats['current_jobs_ready']
      assert_equal 0, @stats.current_jobs_delayed
    end

    it "should raise error for empty tube" do
      assert_raises(Beaneater::NotFoundError) { @beanstalk.tubes.find('fake_tube').stats }
    end
  end # stats

  describe "for #kick" do
    before do
      @time, @time2 = 2.times.map { Time.now.to_i }
      @tube.put "kick #{@time}"
      @tube.put "kick #{@time2}"

      2.times.map { @tube.reserve.bury }
    end

    it "should kick 2 buried jobs" do
      assert_equal 2, @tube.stats.current_jobs_buried
      @tube.kick(2)
      assert_equal 0, @tube.stats.current_jobs_buried
      assert_equal 2, @tube.stats.current_jobs_ready
    end

    it "should kick 1 job when no number is given" do
      @tube.kick
      assert_equal 1, @tube.stats.current_jobs_buried
      assert_equal 1, @tube.stats.current_jobs_ready
    end
  end # kick

  describe "for #clear" do
    @time = Time.now.to_i
    before do
      2.times { |i| @tube.put "to clear success #{i} #{@time}" }
      2.times { |i| @tube.put "to clear delayed #{i} #{@time}", :delay => 5 }
      2.times { |i| @tube.put "to clear bury #{i} #{@time}", :pri => 1 }
      @tube.reserve.bury while @tube.peek(:ready).stats['pri'] == 1
    end

    it "should clear all jobs in tube" do
      tube_counts = lambda { %w(ready buried delayed).map { |s| @tube.stats["current_jobs_#{s}"] } }
      assert_equal [2, 2, 2], tube_counts.call
      @tube.clear
      @tube.stats
      assert_equal [0, 0, 0], tube_counts.call
    end
  end # clear

  describe "when threads share one client" do
    before do
      cleanup_tubes!(%w(shared_a shared_b))
      @a, @b = @beanstalk.tubes['shared_a'], @beanstalk.tubes['shared_b']
      @conn = @beanstalk.connection
    end

    after do
      Beaneater.configure.job_serializer = lambda { |b| b }
      Beaneater.configure.job_parser = lambda { |b| b }
      Beaneater.configure.read_timeout = nil
      client = Beaneater.new('localhost') # @beanstalk may be closed
      %w(shared_a shared_b).each { |name| client.tubes[name].clear }
      client.close
    end

    # Has another thread use shared_b each time this thread lets go of the connection's lock
    def switch_tube_when_unlocked
      conn, main = @conn, Thread.current
      lock = @conn.instance_variable_get(:@mutex)
      lock.define_singleton_method(:synchronize) do |&block|
        super(&block)
      ensure
        Thread.new { conn.transmit('use shared_b') }.join if Thread.current == main && !mon_owned?
      end
      yield
    ensure
      lock.singleton_class.send(:remove_method, :synchronize)
    end

    def ready_jobs(tube)
      tube.stats.current_jobs_ready
    rescue Beaneater::NotFoundError
      0 # beanstalkd drops an empty tube that nobody uses
    end

    # The commands sent while the block runs
    def commands_sent
      sent = []
      @conn.define_singleton_method(:_exchange) { |command| sent << command[/[^\r]*/]; super(command) }
      yield
      sent
    ensure
      @conn.singleton_class.send(:remove_method, :_exchange)
    end

    it "should put, peek and kick in its own tube when another thread uses another" do
      [@a, @b].each do |tube|
        tube.put("#{tube.name} buried")
        tube.reserve(1).bury
        tube.put("#{tube.name} ready")
      end

      switch_tube_when_unlocked do
        assert_equal 'shared_a ready', @a.peek(:ready).body
        assert_equal 'shared_a buried', @a.peek(:buried).body
        @a.kick(1)
        @a.put('new')
      end
      assert_equal [0, 3], [@a.stats.current_jobs_buried, @a.stats.current_jobs_ready]
      assert_equal [1, 1], [@b.stats.current_jobs_buried, @b.stats.current_jobs_ready]
    end

    it "should use its tube again after a pause between attempts" do
      draining = true
      @conn.define_singleton_method(:sleep) { |_| }
      @conn.define_singleton_method(:_exchange) do |command|
        if command.start_with?('put') && draining
          draining = false
          raise Beaneater::DrainingError.new('DRAINING', command)
        end
        super(command)
      end
      switch_tube_when_unlocked { @a.put('drained once') }
      refute draining
      assert_equal [1, 0], [@a, @b].map { |tube| ready_jobs(tube) }
    end

    it "should allow a job_serializer and a job_parser that use the same client" do
      Beaneater.configure.job_serializer = lambda { |body| @b.put('from serializer') if body == 'outer'; body }
      @a.put('outer')
      Beaneater.configure.job_parser = lambda { |body| @b.put('from parser') if body == 'outer'; body }
      assert_equal 'outer', @a.peek(:ready).body
      @a.put('last')
      assert_equal [2, 2], [@a, @b].map { |tube| ready_jobs(tube) }
    end

    it "should know the tube used after an interruption that follows the reply to use" do
      interrupted = false
      @conn.define_singleton_method(:_exchange) do |command|
        response = super(command)
        if command == 'use shared_a' && !interrupted
          interrupted = true
          raise Interrupt
        end
        response
      end
      @b.put('first')
      assert_raises(Interrupt) { @beanstalk.tubes.use('shared_a') }
      assert_equal 'shared_a', @conn.tube_used
      @b.put('second')
      assert_equal [0, 2], [@a, @b].map { |tube| ready_jobs(tube) }
    end

    it "should send use only when the tube changes" do
      sent = commands_sent do
        2.times { @a.put('x') }
        2.times { @beanstalk.tubes.use('shared_b') }
        @b.kick(1)
        conn = @conn
        @a.send(:safe_use) { conn.transmit('kick 2') }
      end
      assert_equal ['use shared_a', 'put 65536 0 120 1', 'put 65536 0 120 1', 'use shared_b', 'kick 1',
                    'use shared_a', 'kick 2'], sent
      @beanstalk.close
      assert_equal 'shared_a', @beanstalk.tubes.use('shared_a')
    end

    # Has a signal handler run each call, one per command that matches, before that command starts
    # (:_exchange) or before its reply is read (:_read_line). Returns what each call raised.
    def raised_in_signal_handler(calls, before, pattern)
      Beaneater.configure.read_timeout = 2 # mixed-up replies would leave one side waiting
      raised = []
      previous = trap('USR1') do
        calls.shift.call
        raised << nil
      rescue StandardError => ex
        raised << ex.class
      end
      signal = false
      @conn.define_singleton_method(before) do |*args|
        if signal && args.last =~ pattern
          signal = false
          Process.kill('USR1', Process.pid)
        end
        super(*args)
      end
      calls.size.times do
        signal = true
        yield
      end
      raised
    ensure
      trap('USR1', previous || 'DEFAULT')
      @conn.singleton_class.send(:remove_method, before)
    end

    def handler_calls
      [-> { @b.put('from handler') }, -> { @b.peek(:ready) }, -> { @b.kick }, -> { @b.stats },
       -> { @beanstalk.tubes.use('shared_b') }]
    end

    it "should refuse a command from a signal handler that interrupts another command" do
      @a.put('job')
      raised = raised_in_signal_handler(handler_calls, :_read_line, /\Apeek-ready/) do
        assert_equal 'job', @a.peek(:ready).body
      end
      assert_equal [ThreadError] * 5, raised
      assert_equal [1, 0], [@a, @b].map { |tube| ready_jobs(tube) }
    end

    it "should refuse a command from a signal handler that interrupts a put from a job_parser" do
      @a.put('outer')
      Beaneater.configure.job_parser = lambda { |body| @a.put('from parser') if body == 'outer'; body }
      raised = raised_in_signal_handler(handler_calls, :_exchange, /\Aput/) { @a.peek(:ready) }
      assert_equal [ThreadError] * 5, raised
      assert_equal [6, 0], [@a, @b].map { |tube| ready_jobs(tube) }
    end
  end
end # Beaneater::Tube
