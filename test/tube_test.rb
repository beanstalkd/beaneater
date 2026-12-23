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
      @ta = 'shared_a'
      @tb = 'shared_b'
      cleanup_tubes!([@ta, @tb])
    end

    after do
      Beaneater.configure.job_serializer = lambda { |b| b }
      Beaneater.configure.job_parser = lambda { |b| b }
      cleanup_tubes!([@ta, @tb])
    end

    it "puts each thread's job into its own tube even while job_serializer yields" do
      in_serializer = Queue.new
      resume_a = Queue.new
      Beaneater.configure.job_serializer = lambda do |body|
        if body == 'from-a'
          in_serializer << true
          resume_a.pop
        end
        body
      end

      t1 = Thread.new { @beanstalk.tubes[@ta].put('from-a') }
      in_serializer.pop
      @beanstalk.tubes[@tb].put('from-b')
      resume_a << true
      t1.join

      assert_equal 'from-a', @beanstalk.tubes[@ta].peek(:ready)&.body
      assert_equal 'from-b', @beanstalk.tubes[@tb].peek(:ready)&.body
      assert_equal 1, @beanstalk.tubes[@ta].stats.current_jobs_ready
      assert_equal 1, @beanstalk.tubes[@tb].stats.current_jobs_ready
    end

    it "keeps use and put/peek/kick atomic when another thread switches tubes" do
      # Seed both tubes (bury first so ready jobs stay ready) before hooking transmit/_exchange
      @beanstalk.tubes[@ta].put('a-buried')
      @beanstalk.tubes[@ta].reserve.bury
      @beanstalk.tubes[@tb].put('b-buried')
      @beanstalk.tubes[@tb].reserve.bury
      @beanstalk.tubes[@ta].put('a-ready')
      @beanstalk.tubes[@tb].put('b-ready')

      # Helper that deterministically triggers another thread to switch tubes to @tb
      # right after "use @ta" finishes (either between separate transmits on buggy code,
      # or between _exchange("use @ta") and the command inside _attempt on fixed code).
      interleave_with_tb = lambda do |&op|
        conn = @beanstalk.connection
        triggered = false
        in_tubed_transmit = false
        b_thread = nil
        b_done = Queue.new
        ta, tb, client = @ta, @tb, @beanstalk

        conn.define_singleton_method(:transmit) do |cmd, **opts|
          prev = in_tubed_transmit
          in_tubed_transmit = true if opts[:tube]
          res = super(cmd, **opts)
          if !triggered && cmd == "use #{ta}"
            triggered = true
            b_thread = Thread.new { client.tubes.use(tb); b_done << true }
            Timeout.timeout(2) { b_done.pop }
          end
          res
        ensure
          in_tubed_transmit = prev
        end

        conn.define_singleton_method(:_exchange) do |cmd|
          res = super(cmd)
          if in_tubed_transmit && !triggered && cmd == "use #{ta}"
            triggered = true
            b_thread = Thread.new { client.tubes.use(tb); b_done << true }
            # Give thread B a chance to race into transmit while A is between use and the command
            sleep 0.02
          end
          res
        end

        begin
          client.tubes.use('default') # neither @ta nor @tb, so both threads must send "use"
          result = op.call
          b_thread&.join(2)
          result
        ensure
          conn.singleton_class.send(:remove_method, :transmit) if conn.singleton_methods(false).include?(:transmit)
          conn.singleton_class.send(:remove_method, :_exchange) if conn.singleton_methods(false).include?(:_exchange)
        end
      end

      # 1. put: must land in @ta, not @tb
      interleave_with_tb.call { @beanstalk.tubes[@ta].put('a-new') }
      assert_equal 2, @beanstalk.tubes[@ta].stats.current_jobs_ready
      assert_equal 1, @beanstalk.tubes[@tb].stats.current_jobs_ready

      # 2. peek: must return @ta's ready job, not @tb's
      peeked = interleave_with_tb.call { @beanstalk.tubes[@ta].peek(:ready) }
      assert_equal 'a-ready', peeked.body

      # 3. kick: must kick @ta's buried job, leaving @tb's buried
      interleave_with_tb.call { @beanstalk.tubes[@ta].kick(1) }
      assert_equal 0, @beanstalk.tubes[@ta].stats.current_jobs_buried
      assert_equal 1, @beanstalk.tubes[@tb].stats.current_jobs_buried
    end

    it "allows job_serializer and job_parser to use the same client without corrupting tubes" do
      Beaneater.configure.job_serializer = lambda do |body|
        @beanstalk.tubes[@tb].put('from-serializer') if body == 'outer'
        body
      end
      @beanstalk.tubes[@ta].put('outer')
      Beaneater.configure.job_serializer = lambda { |b| b }

      assert_equal 'outer', @beanstalk.tubes[@ta].peek(:ready).body
      assert_equal 'from-serializer', @beanstalk.tubes[@tb].peek(:ready).body

      Beaneater.configure.job_parser = lambda do |body|
        @beanstalk.tubes[@tb].put('from-parser') if body == 'outer'
        body
      end
      assert_equal 'outer', @beanstalk.tubes[@ta].peek(:ready).body
      Beaneater.configure.job_parser = lambda { |b| b }

      assert_equal 2, @beanstalk.tubes[@tb].stats.current_jobs_ready
    end

    it "keeps connection.tube_used in sync with the server under concurrent tubes.use calls" do
      conn = @beanstalk.connection
      b_done = Queue.new
      triggered = false
      ta, tb, client = @ta, @tb, @beanstalk

      conn.define_singleton_method(:transmit) do |cmd, **opts|
        res = super(cmd, **opts)
        if !triggered && cmd == "use #{ta}"
          triggered = true
          Thread.new { client.tubes.use(tb); b_done << true }
          Timeout.timeout(2) { b_done.pop }
        end
        res
      end

      client.tubes.use('default')
      client.tubes.use(ta)
      assert_equal client.tubes.used.name, conn.tube_used
    ensure
      conn.singleton_class.send(:remove_method, :transmit) if conn && conn.singleton_methods(false).include?(:transmit)
    end
  end
end # Beaneater::Tube
