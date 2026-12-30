require_relative 'test_helper'
require 'active_job'
require 'active_job/queue_adapters/resque_adapter'

ActiveJob::Base.logger = Logger.new(nil)

class SomeActiveJob < ActiveJob::Base
  self.queue_adapter = :resque
  queue_as :active

  def perform(*_args); end
end

class KeywordActiveJob < ActiveJob::Base
  self.queue_adapter = :resque
  queue_as :active

  cattr_accessor :performed

  def perform(name, user_id:)
    self.class.performed = [name, user_id]
  end
end

context 'Active Job' do
  setup do
    Resque::Scheduler.quiet = true
    Resque.data_store.redis.flushall
  end

  test 'enqueue_at delays a job that performs through Active Job' do
    timestamp = Time.now + 60
    Resque.enqueue_at(timestamp, SomeActiveJob, 'path')

    Resque::Scheduler.enqueue_delayed_items_for_timestamp(timestamp.to_i)
    SomeActiveJob.any_instance.expects(:perform).with('path')
    Resque.reserve('active').perform
  end

  test 'enqueue_at_with_queue overrides queue_as' do
    timestamp = Time.now + 60
    Resque.enqueue_at_with_queue('other', timestamp, SomeActiveJob)

    assert_equal 'other',
                 Resque.next_item_for_timestamp(timestamp.to_i)['queue']
  end

  {
    enqueue_at: ->(*args, **kw) { Resque.enqueue_at(Time.now + 60, *args, **kw) },
    enqueue_in: ->(*args, **kw) { Resque.enqueue_in(60, *args, **kw) },
    enqueue_at_with_queue: lambda do |*args, **kw|
      Resque.enqueue_at_with_queue('active', Time.now + 60, *args, **kw)
    end,
    enqueue_in_with_queue: lambda do |*args, **kw|
      Resque.enqueue_in_with_queue('active', 60, *args, **kw)
    end,
    delay_or_enqueue_at: lambda do |*args, **kw|
      Resque.delay_or_enqueue_at(Time.now + 60, *args, **kw)
    end,
    delay_or_enqueue_in: lambda do |*args, **kw|
      Resque.delay_or_enqueue_in(60, *args, **kw)
    end
  }.each do |name, enqueue|
    test "#{name} passes keywords to the job" do
      KeywordActiveJob.performed = nil
      enqueue.call(KeywordActiveJob, 'path', user_id: 1)

      Resque::Scheduler.enqueue_delayed_items_for_timestamp(
        Resque.delayed_queue_peek(0, 1).first
      )
      Resque.reserve('active').perform
      assert_equal ['path', 1], KeywordActiveJob.performed
    end
  end

  test 'enqueue_from_config uses queue_as unless a queue is configured' do
    Resque::Scheduler.enqueue_from_config(
      'class' => 'SomeActiveJob', 'args' => 'path'
    )
    Resque::Scheduler.enqueue_from_config(
      'class' => 'SomeActiveJob', 'queue' => 'other'
    )

    assert_equal 1, Resque.size('other')
    SomeActiveJob.any_instance.expects(:perform).with('path')
    Resque.reserve('active').perform
  end
end
