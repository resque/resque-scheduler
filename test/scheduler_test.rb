# vim:fileencoding=utf-8
require_relative 'test_helper'
require 'ostruct'

context 'Resque::Scheduler' do
  setup do
    Resque::Scheduler.configure do |c|
      c.dynamic = false
      c.quiet = true
      c.env = nil
      c.app_name = nil
    end
    Resque.data_store.redis.flushall
    Resque::Scheduler.clear_schedule!
    Resque::Scheduler.send(:instance_variable_set, :@scheduled_jobs, {})
    Resque::Scheduler.send(:instance_variable_set, :@shutdown, false)
  end

  test 'enqueue constantizes' do
    Resque::Scheduler.env = 'production'
    config = {
      'cron' => '* * * * *',
      'class' => 'SomeRealClass',
      'args' => '/tmp'
    }
    Resque::Job.expects(:create).with(
      SomeRealClass.queue, SomeRealClass, '/tmp'
    )
    Resque::Scheduler.enqueue_from_config(config)
  end

  test 'poll_sleep_loop is not stretched by the wall clock going backwards' do
    Resque::Scheduler.poll_sleep_amount = 5
    now = Time.now
    Time.stubs(:now).returns(now, now - 3600)
    Resque::Scheduler.expects(:sleep).with { |seconds| seconds <= 5 }.raises(Interrupt)

    Resque::Scheduler.send(:poll_sleep_loop)
  ensure
    Resque::Scheduler.poll_sleep_amount = nil
  end

  context 'enqueue_from_config hooks' do
    def config
      {
        'cron' => '* * * * *',
        'class' => 'SomeJobWithResqueHooks',
        'args' => '/tmp'
      }
    end

    test 'runs only Resque hooks by default' do
      Resque::Job.expects(:create).with(
        SomeJobWithResqueHooks.queue, SomeJobWithResqueHooks, '/tmp'
      )
      SomeJobWithResqueHooks.expects(:before_schedule).never
      SomeJobWithResqueHooks.expects(:before_delayed_enqueue_example).never
      SomeJobWithResqueHooks.expects(:before_recurring_example).never
      SomeJobWithResqueHooks.expects(:before_enqueue_example).with('/tmp')
      SomeJobWithResqueHooks.expects(:after_enqueue_example).with('/tmp')
      SomeJobWithResqueHooks.expects(:after_recurring_example).never
      SomeJobWithResqueHooks.expects(:after_schedule).never

      Resque::Scheduler.enqueue_from_config(config)
    end

    test 'runs before_delayed_enqueue before Resque hooks for delayed jobs' do
      hooks = sequence('hooks')
      SomeJobWithResqueHooks.expects(:before_delayed_enqueue_example)
                            .with('/tmp').in_sequence(hooks)
      SomeJobWithResqueHooks.expects(:before_enqueue_example).with('/tmp').in_sequence(hooks)
      Resque::Job.expects(:create).with(
        SomeJobWithResqueHooks.queue, SomeJobWithResqueHooks, '/tmp'
      ).in_sequence(hooks)
      SomeJobWithResqueHooks.expects(:after_enqueue_example).with('/tmp').in_sequence(hooks)
      SomeJobWithResqueHooks.expects(:before_recurring_example).never
      SomeJobWithResqueHooks.expects(:after_recurring_example).never

      Resque::Scheduler.enqueue_from_config(config, :delayed)
    end

    test 'wraps Resque hooks in recurring hooks for schedule entries' do
      hooks = sequence('hooks')
      SomeJobWithResqueHooks.expects(:before_recurring_example).with('/tmp').in_sequence(hooks)
      SomeJobWithResqueHooks.expects(:before_enqueue_example).with('/tmp').in_sequence(hooks)
      Resque::Job.expects(:create).with(
        SomeJobWithResqueHooks.queue, SomeJobWithResqueHooks, '/tmp'
      ).in_sequence(hooks)
      SomeJobWithResqueHooks.expects(:after_enqueue_example).with('/tmp').in_sequence(hooks)
      SomeJobWithResqueHooks.expects(:after_recurring_example).with('/tmp').in_sequence(hooks)
      SomeJobWithResqueHooks.expects(:before_delayed_enqueue_example).never

      Resque::Scheduler.enqueue_from_config(config, :recurring)
    end

    test 'rejects unknown hooks' do
      Resque::Job.expects(:create).never

      assert_raises(ArgumentError) do
        Resque::Scheduler.enqueue_from_config(config, :schedule)
      end
    end

    test 'rejects unknown hooks for a class that cannot be resolved' do
      Resque::Job.expects(:create).never

      assert_raises(ArgumentError) do
        Resque::Scheduler.enqueue_from_config(
          { 'class' => 'NoSuchJobClass', 'queue' => 'some_queue' }, :schedule
        )
      end
    end
  end

  test 'enqueue_from_config respects queue params' do
    config = {
      'cron' => '* * * * *',
      'class' => 'SomeIvarJob',
      'queue' => 'high'
    }
    Resque.expects(:enqueue_to).with('high', SomeIvarJob)
    Resque::Scheduler.enqueue_from_config(config)
  end

  test 'config makes it into the rufus_scheduler' do
    assert_equal(0, Resque::Scheduler.rufus_scheduler.jobs.size)

    Resque.schedule = {
      'some_ivar_job' => {
        'cron' => '* * * * *',
        'class' => 'SomeIvarJob',
        'args' => '/tmp'
      }
    }
    Resque::Scheduler.load_schedule!

    assert_equal(1, Resque::Scheduler.rufus_scheduler.jobs.size)
    assert Resque::Scheduler.scheduled_jobs.include?('some_ivar_job')
  end

  test 'can reload schedule' do
    Resque::Scheduler.dynamic = true
    Resque.schedule = {
      'some_ivar_job' => {
        'cron' => '* * * * *',
        'class' => 'SomeIvarJob',
        'args' => '/tmp'
      }
    }

    Resque::Scheduler.load_schedule!

    assert_equal(1, Resque::Scheduler.rufus_scheduler.jobs.size)
    assert Resque::Scheduler.scheduled_jobs.include?('some_ivar_job')

    Resque.redis.del(:schedules)
    Resque.schedule = {
      'some_ivar_job2' => {
        'cron' => '* * * * *',
        'class' => 'SomeIvarJob',
        'args' => '/tmp/2'
      }
    }

    Resque::Scheduler.reload_schedule!

    assert_equal(1, Resque::Scheduler.rufus_scheduler.jobs.size)

    assert_equal '/tmp/2', Resque.schedule['some_ivar_job2']['args']
    assert Resque::Scheduler.scheduled_jobs.include?('some_ivar_job2')
  end

  test 'load_schedule_job loads a schedule' do
    Resque::Scheduler.load_schedule_job(
      'some_ivar_job',
      'cron' => '* * * * *',
      'class' => 'SomeIvarJob',
      'args' => '/tmp'
    )

    assert_equal(1, Resque::Scheduler.rufus_scheduler.jobs.size)
    assert_equal(1, Resque::Scheduler.scheduled_jobs.size)
    assert Resque::Scheduler.scheduled_jobs.keys.include?('some_ivar_job')
  end

  test 'load_schedule_job skips an invalid cron with options' do
    Resque::Scheduler.expects(:log_error).with(
      regexp_matches(/Invalid cron schedule for bad_job:/)
    )

    Resque::Scheduler.load_schedule_job(
      'bad_job',
      'cron' => ['not a cron', { 'allow_overlapping' => 'true' }],
      'class' => 'SomeIvarJob'
    )

    assert_empty Resque::Scheduler.rufus_scheduler.jobs
    assert_empty Resque::Scheduler.scheduled_jobs
  end

  test 'load_schedule continues after an invalid cron' do
    Resque.schedule = {
      'bad_job' => { 'cron' => 'not a cron', 'class' => 'SomeIvarJob' },
      'good_job' => { 'cron' => '* * * * *', 'class' => 'SomeIvarJob' }
    }
    Resque::Scheduler.expects(:log_error).with(
      regexp_matches(/Invalid cron schedule for bad_job:/)
    )

    Resque::Scheduler.load_schedule!

    assert_equal ['good_job'], Resque::Scheduler.scheduled_jobs.keys
    assert_equal 1, Resque::Scheduler.rufus_scheduler.jobs.size
  end

  test 'load_schedule continues after invalid persistent schedules' do
    Resque::Scheduler.dynamic = true
    {
      'not_json' => '{oops', 'not_a_hash' => 'null',
      'bad_every' => { 'class' => 'SomeIvarJob', 'every' => { 'oops' => 1 } }.to_json,
      'good_job' => { 'class' => 'SomeIvarJob', 'every' => '1h' }.to_json
    }.each { |name, config| Resque.redis.hset(:persistent_schedules, name, config) }

    Resque::Scheduler.load_schedule!

    assert_equal ['good_job'], Resque::Scheduler.scheduled_jobs.keys
  end

  test 'load_schedule_job accepts an array of envs' do
    Resque::Scheduler.env = 'production'
    { 'ours' => %w(staging production), 'theirs' => %w(staging) }.each do |name, envs|
      Resque::Scheduler.load_schedule_job(
        name, 'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'rails_env' => envs
      )
    end

    assert_equal ['ours'], Resque::Scheduler.scheduled_jobs.keys
  end

  test 'load_schedule_job with every with options' do
    Resque::Scheduler.load_schedule_job(
      'some_ivar_job',
      'every' => ['30s', { 'first_in' => '60s' }],
      'class' => 'SomeIvarJob',
      'args' => '/tmp'
    )

    assert_equal(1, Resque::Scheduler.rufus_scheduler.jobs.size)
    assert_equal(1, Resque::Scheduler.scheduled_jobs.size)
    assert Resque::Scheduler.scheduled_jobs.keys.include?('some_ivar_job')
    job = Resque::Scheduler.scheduled_jobs['some_ivar_job']
    assert job.opts.keys.include?(:first_in)
  end

  test 'reload_schedule! keeps the options of every' do
    Resque.schedule = {
      'some_ivar_job' => {
        'every' => ['30s', { 'first_in' => '60s' }],
        'class' => 'SomeIvarJob',
        'args' => '/tmp'
      }
    }

    2.times do
      Resque::Scheduler.reload_schedule!
      job = Resque::Scheduler.scheduled_jobs['some_ivar_job']
      assert_equal('60s', job.opts[:first_in])
    end
  end

  test 'load_schedule_job with every fixnum' do
    Resque::Scheduler.load_schedule_job(
      'some_ivar_job',
      'every' => 30,
      'class' => 'SomeIvarJob',
      'args' => '/tmp'
    )

    assert_equal(1, Resque::Scheduler.rufus_scheduler.jobs.size)
    assert_equal(1, Resque::Scheduler.scheduled_jobs.size)
    assert Resque::Scheduler.scheduled_jobs.keys.include?('some_ivar_job')
    job = Resque::Scheduler.rufus_scheduler.jobs.first
    next_times = job.next_times(2)
    assert_equal(30, next_times[1] - next_times[0])
  end

  test 'load_schedule_job with cron with options' do
    Resque::Scheduler.load_schedule_job(
      'some_ivar_job',
      'cron' => ['* * * * *', { 'allow_overlapping' => 'true' }],
      'class' => 'SomeIvarJob',
      'args' => '/tmp'
    )

    assert_equal(1, Resque::Scheduler.rufus_scheduler.jobs.size)
    assert_equal(1, Resque::Scheduler.scheduled_jobs.size)
    assert Resque::Scheduler.scheduled_jobs.keys.include?('some_ivar_job')
    job = Resque::Scheduler.scheduled_jobs['some_ivar_job']
    assert job.opts.keys.include?(:allow_overlapping)
  end

  test 'load_schedule_job without cron' do
    Resque::Scheduler.load_schedule_job(
      'some_ivar_job',
      'class' => 'SomeIvarJob',
      'args' => '/tmp'
    )

    assert_equal(0, Resque::Scheduler.rufus_scheduler.jobs.size)
    assert_equal(0, Resque::Scheduler.scheduled_jobs.size)
    assert !Resque::Scheduler.scheduled_jobs.keys.include?('some_ivar_job')
  end

  test 'load_schedule_job with an empty cron' do
    Resque::Scheduler.load_schedule_job(
      'some_ivar_job',
      'cron' => '',
      'class' => 'SomeIvarJob',
      'args' => '/tmp'
    )

    assert_equal(0, Resque::Scheduler.rufus_scheduler.jobs.size)
    assert_equal(0, Resque::Scheduler.scheduled_jobs.size)
    assert !Resque::Scheduler.scheduled_jobs.keys.include?('some_ivar_job')
  end

  test 'load_schedule_job updates last_enqueued_at' do
    name = 'some_ivar_job'

    Resque::Scheduler.load_schedule_job(
      name,
      'every' => '0.3s',
      'class' => 'SomeIvarJob',
      'args' => '/tmp'
    )
    last_enqueued_at = sleep_until(10) do
      Resque.get_last_enqueued_at(name)
    end
    Resque.last_enqueued_at(name, '')
    assert !last_enqueued_at.nil?
  end

  test 'load_schedule_job does not update last_enqueued_at' do
    name = 'some_ivar_job'
    Resque::Scheduler.stubs(:enqueue).raises(StandardError, 'Test')

    Resque::Scheduler.load_schedule_job(
      name,
      'every' => '0.3s',
      'class' => 'SomeIvarJob',
      'args' => '/tmp'
    )
    last_enqueued_at = sleep_until(10) do
      Resque.get_last_enqueued_at(name)
    end

    Resque::Scheduler.unstub(:enqueue)
    Resque.last_enqueued_at(name, '')
    assert last_enqueued_at.nil?
  end

  test 'update_schedule' do
    Resque::Scheduler.dynamic = true
    Resque.schedule = {
      'some_ivar_job' => {
        'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => '/tmp'
      },
      'another_ivar_job' => {
        'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => '/tmp/5'
      },
      'stay_put_job' => {
        'cron' => '* * * * *', 'class' => 'SomeJob', 'args' => '/tmp'
      }
    }

    Resque::Scheduler.load_schedule!

    Resque.set_schedule(
      'some_ivar_job',
      'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => '/tmp/2 '
    )
    Resque.set_schedule(
      'new_ivar_job',
      'cron' => '* * * * *', 'class' => 'SomeJob', 'args' => '/tmp/3 '
    )
    Resque.set_schedule(
      'stay_put_job',
      'cron' => '* * * * *', 'class' => 'SomeJob', 'args' => '/tmp '
    )
    Resque.remove_schedule('another_ivar_job')

    Resque::Scheduler.update_schedule

    assert_equal(3, Resque::Scheduler.rufus_scheduler.jobs.size)
    assert_equal(3, Resque::Scheduler.scheduled_jobs.size)
    %w(some_ivar_job new_ivar_job stay_put_job).each do |job_name|
      assert Resque::Scheduler.scheduled_jobs.keys.include?(job_name)
      assert Resque.schedule.keys.include?(job_name)
    end
    assert !Resque::Scheduler.scheduled_jobs.keys.include?('another_ivar_job')
    assert !Resque.schedule.keys.include?('another_ivar_job')
    assert_equal 0, Resque.redis.scard(:schedules_changed)
  end

  test 'update_schedule when all jobs have been removed' do
    Resque::Scheduler.dynamic = true
    Resque.schedule = {
      'some_ivar_job' => {
        'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => '/tmp'
      }
    }

    Resque::Scheduler.load_schedule!

    Resque.remove_schedule('some_ivar_job')

    Resque::Scheduler.update_schedule

    assert_equal(0, Resque::Scheduler.rufus_scheduler.jobs.size)
    assert_equal(0, Resque::Scheduler.scheduled_jobs.size)
    assert_equal([], Resque::Scheduler.scheduled_jobs.keys)
    assert_equal 0, Resque.redis.scard(:schedules_changed)
  end

  test 'update_schedule with mocks' do
    Resque::Scheduler.dynamic = true
    Resque.schedule = {
      'some_ivar_job' => {
        'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => '/tmp'
      },
      'another_ivar_job' => {
        'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => '/tmp/5'
      },
      'stay_put_job' => {
        'cron' => '* * * * *', 'class' => 'SomeJob', 'args' => '/tmp'
      }
    }

    Resque::Scheduler.load_schedule!

    Resque.set_schedule(
      'some_ivar_job',
      'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => '/tmp/2 '
    )
    Resque.set_schedule(
      'new_ivar_job',
      'cron' => '* * * * *', 'class' => 'SomeJob', 'args' => '/tmp/3 '
    )
    Resque.set_schedule(
      'stay_put_job',
      'cron' => '* * * * *', 'class' => 'SomeJob', 'args' => '/tmp '
    )
    Resque.remove_schedule('another_ivar_job')

    Resque::Scheduler.update_schedule

    assert_equal(3, Resque::Scheduler.scheduled_jobs.size)
    %w(some_ivar_job new_ivar_job stay_put_job).each do |job_name|
      assert Resque::Scheduler.scheduled_jobs.keys.include?(job_name)
      assert Resque.schedule.keys.include?(job_name)
    end
    assert !Resque::Scheduler.scheduled_jobs.keys.include?('another_ivar_job')
    assert !Resque.schedule.keys.include?('another_ivar_job')
    assert_equal 0, Resque.redis.scard(:schedules_changed)
  end

  test 'update_schedule reloads the schedule once for many changes' do
    Resque::Scheduler.dynamic = true
    Resque.schedule = (1..3).to_h do |i|
      ["job#{i}", { 'cron' => '* * * * *', 'class' => 'SomeIvarJob' }]
    end
    Resque::Scheduler.load_schedule!
    Resque.remove_schedule(%w(job1 job2))

    Resque.expects(:all_schedules).once.returns(Resque.schedule)
    Resque::Scheduler.update_schedule

    assert_equal %w(job3), Resque::Scheduler.scheduled_jobs.keys
    assert_equal 0, Resque.redis.scard(:schedules_changed)
  end

  test 'update_schedule keeps the changed names when the reload fails' do
    Resque::Scheduler.dynamic = true
    Resque.remove_schedule(%w(job1 job2), false)

    Resque.expects(:reload_schedule!).raises(Redis::TimeoutError)
    assert_raises(Redis::TimeoutError) { Resque::Scheduler.update_schedule }

    assert_equal %w(job1 job2), Resque.redis.smembers(:schedules_changed).sort
  end

  test 'concurrent update_schedule calls' do
    Resque::Scheduler.dynamic = true
    Resque::Scheduler.load_schedule!
    jobs_count = 100

    background_delayed_update = Thread.new do
      sleep(0.01)
      Resque::Scheduler.update_schedule
    end

    (0...jobs_count).each do |i|
      Resque.set_schedule(
        "some_ivar_job#{i}",
        'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => "/tmp/#{i}"
      )
    end

    background_delayed_update.join
    Resque::Scheduler.update_schedule
    assert_equal(jobs_count, Resque::Scheduler.rufus_scheduler.jobs.size)
    assert_equal(jobs_count, Resque::Scheduler.scheduled_jobs.size)
    assert_equal 0, Resque.redis.scard(:schedules_changed)
  end

  test 'schedule= sets the schedule' do
    Resque::Scheduler.dynamic = true
    Resque.schedule = {
      'my_ivar_job' => {
        'cron' => '* * * * *',
        'class' => 'SomeIvarJob',
        'args' => '/tmp/75'
      }
    }
    assert_equal(
      { 'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => '/tmp/75' },
      Resque.schedule['my_ivar_job']
    )
  end

  test 'schedule= removes schedules not present in the given ' \
       'schedule argument' do
    Resque::Scheduler.dynamic = true

    Resque.schedule = {
      'old_job' => { 'cron' => '* * * * *', 'class' => 'OldJob' }
    }
    assert_equal(
      { 'old_job' => { 'cron' => '* * * * *', 'class' => 'OldJob' } },
      Resque.schedule
    )

    Resque.schedule = {
      'new_job' => { 'cron' => '* * * * *', 'class' => 'NewJob' }
    }
    Resque.reload_schedule!
    assert_equal(
      { 'new_job' => { 'cron' => '* * * * *', 'class' => 'NewJob' } },
      Resque.schedule
    )
  end

  test "schedule= uses job name as 'class' argument if it's missing" do
    Resque::Scheduler.dynamic = true
    Resque.schedule = { 'SomeIvarJob' => {
      'cron' => '* * * * *', 'args' => '/tmp/75'
    } }
    assert_equal(
      { 'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => '/tmp/75' },
      Resque.schedule['SomeIvarJob']
    )
    assert_equal('SomeIvarJob', Resque.schedule['SomeIvarJob']['class'])
  end

  test 'schedule= does not mutate argument' do
    schedule = { 'SomeIvarJob' => {
      'cron' => '* * * * *', 'args' => '/tmp/75'
    } }
    Resque.schedule = schedule
    assert !schedule['SomeIvarJob'].key?('class')
  end

  test 'set_schedule can set an individual schedule' do
    Resque.set_schedule(
      'some_ivar_job',
      'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => '/tmp/22'
    )
    assert_equal(
      { 'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => '/tmp/22' },
      Resque.schedule['some_ivar_job']
    )
    assert Resque.redis.sismember(:schedules_changed, 'some_ivar_job')
  end

  test 'fetch_schedule returns a schedule' do
    Resque.schedule = {
      'some_ivar_job2' => {
        'cron' => '* * * * *',
        'class' => 'SomeIvarJob',
        'args' => '/tmp/33'
      }
    }
    assert_equal(
      { 'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => '/tmp/33' },
      Resque.fetch_schedule('some_ivar_job2')
    )
  end

  test 'remove_schedule removes a schedule' do
    Resque.set_schedule(
      'some_ivar_job3',
      'cron' => '* * * * *',
      'class' => 'SomeIvarJob',
      'args' => '/tmp/44',
      'persist' => true
    )
    Resque::Scheduler.load_schedule!
    Resque.remove_schedule('some_ivar_job3')
    assert_equal nil, Resque.redis.hget(:schedules, 'some_ivar_job3')
    assert Resque.redis.sismember(:schedules_changed, 'some_ivar_job3')
    assert_equal [], Resque.redis.smembers(:persisted_schedules)
  end

  test 'remove_schedule removes several schedules with one reload' do
    %w(job1 job2 job3).each do |name|
      Resque.set_schedule(
        name, { 'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'persist' => true }, false
      )
    end
    Resque.set_schedule('job4', { 'cron' => '* * * * *', 'class' => 'SomeIvarJob' }, false)

    Resque.expects(:reload_schedule!).once
    Resque.remove_schedule(%w(job1 job2 job4))

    assert_equal %w(job3), Resque.redis.hkeys(:persistent_schedules)
    assert_equal %w(job3), Resque.all_schedules.keys & %w(job1 job2 job3 job4)
    assert_equal %w(job1 job2 job3 job4), Resque.redis.smembers(:schedules_changed).sort
  end

  test 'remove_schedule does not reload schedule when disabling reload flag' do
    assert_equal true, Resque.schedule['some_ivar_job4'].nil?

    Resque.set_schedule(
      'some_ivar_job4', {
        'cron' => '* * * * *',
        'class' => 'SomeIvarJob',
        'args' => '/tmp/44',
        'persist' => true
      },
      false
    )

    Resque.set_schedule(
      'some_ivar_job5', {
        'cron' => '* * * * *',
        'class' => 'SomeIvarJob',
        'args' => '/tmp/44',
        'persist' => true
      },
      false
    )

    Resque.remove_schedule('some_ivar_job4', false)

    assert_equal true, Resque.schedule['some_ivar_job5'].nil?

    Resque.remove_schedule('some_ivar_job5')

    assert_equal true, Resque.schedule['some_ivar_job4'].nil?
    assert_equal true, Resque.schedule['some_ivar_job5'].nil?
    assert Resque.redis.sismember(:schedules_changed, 'some_ivar_job4')
    assert Resque.redis.sismember(:schedules_changed, 'some_ivar_job5')
    assert_equal [], Resque.redis.smembers(:persisted_schedules)
  end

  context 'persist_dynamic_schedules' do
    setup do
      Resque.data_store.redis.flushall
      Resque::Scheduler.persist_dynamic_schedules = true
    end

    teardown { Resque::Scheduler.persist_dynamic_schedules = nil }

    def persisted
      Resque.redis.hkeys(:persistent_schedules).sort
    end

    test 'set_schedule persists unless the schedule passes persist: false' do
      Resque.set_schedule('on', 'cron' => '* * * * *', 'class' => 'SomeIvarJob')
      Resque.set_schedule('off', 'cron' => '* * * * *', 'class' => 'SomeIvarJob',
                                 :persist => false)

      assert_equal %w(on), persisted
    end

    test 'schedule= only persists entries that set persist: true' do
      [true, false].each do |setting|
        Resque.data_store.redis.flushall
        Resque::Scheduler.persist_dynamic_schedules = setting
        Resque.schedule = {
          'static' => { 'cron' => '* * * * *', 'class' => 'SomeIvarJob' },
          'blank' => { 'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'persist' => nil },
          'kept' => { 'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'persist' => true }
        }

        assert_equal %w(kept), persisted
      end
    end

    test 'reads PERSIST_DYNAMIC_SCHEDULES when unset' do
      Resque::Scheduler.persist_dynamic_schedules = nil
      Resque::Scheduler.environment = { 'PERSIST_DYNAMIC_SCHEDULES' => 'true' }
      assert Resque::Scheduler.persist_dynamic_schedules

      Resque::Scheduler.persist_dynamic_schedules = false
      refute Resque::Scheduler.persist_dynamic_schedules
    ensure
      Resque::Scheduler.environment = nil
    end
  end

  test 'persisted schedules' do
    Resque.set_schedule(
      'some_ivar_job',
      'cron' => '* * * * *',
      'class' => 'SomeIvarJob',
      'args' => '/tmp/2',
      'persist' => true
    )
    Resque.set_schedule(
      'new_ivar_job',
      'cron' => '* * * * *',
      'class' => 'SomeJob',
      'args' => '/tmp/3 '
    )

    Resque.schedule = {
      'a_schedule' => {
        'cron' => '* * * * *', 'class' => 'SomeOtherJob', 'args' => '/tmp'
      }
    }
    Resque::Scheduler.load_schedule!

    assert_equal(
      { 'cron' => '* * * * *', 'class' => 'SomeIvarJob', 'args' => '/tmp/2' },
      Resque.schedule['some_ivar_job']
    )
    assert_equal(nil, Resque.schedule['some_job'])
  end

  test 'adheres to lint' do
    assert_nothing_raised do
      Resque::Plugin.lint(Resque::Scheduler)
      Resque::Plugin.lint(Resque::Scheduler::Extension)
    end
  end

  test 'procline contains app_name when present' do
    Resque::Scheduler.app_name = 'foo'
    assert Resque::Scheduler.send(:build_procline, 'bar') =~ /\[foo\]:/
  end

  test 'procline omits app_name when absent' do
    Resque::Scheduler.app_name = nil
    assert Resque::Scheduler.send(:build_procline, 'bar') =~
           /#{Resque::Scheduler.send(:internal_name)}: bar/
  end

  test 'procline contains env when present' do
    Resque::Scheduler.env = 'xyz'
    assert Resque::Scheduler.send(:build_procline, 'cage') =~ /\[xyz\]: cage/
  end

  test 'procline omits env when absent' do
    Resque::Scheduler.env = nil
    assert Resque::Scheduler.send(:build_procline, 'cage') =~
           /#{Resque::Scheduler.send(:internal_name)}: cage/
  end

  test 'gracefully shuts down rufus-scheduler threads' do
    if RUBY_ENGINE == 'jruby' || RUBY_PLATFORM =~ /mingw|windows/i
      omit("forking is not supported on #{RUBY_ENGINE}/#{RUBY_PLATFORM} but " \
           'this behaviour is best tested using forks')
    end

    class BeforeEnqueueJob
      @queue = :quick

      class << self
        def before_enqueue_example(*)
          return false if enqueue_started?
          enqueue_started!

          sleep 5
          true
        end

        def enqueue_started?
          Resque.redis.get('before_enqueue_job:enqueued') == 'true'
        end

        def perform(*)
        end

        private

        def enqueue_started!
          Resque.redis.set('before_enqueue_job:enqueued', 'true')
        end
      end
    end

    schedule = {
      'BeforeEnqueueJob' => { cron: '* * * * * *', class: 'BeforeEnqueueJob' }
    }

    pid = fork do
      Resque::Scheduler.clear_schedule!
      Resque.schedule = schedule
      Resque::Scheduler.run
    end

    begin
      30.times do
        break if BeforeEnqueueJob.enqueue_started?
        sleep 0.1
      end
    ensure
      Process.kill('TERM', pid)
      Process.wait(pid)
    end

    assert BeforeEnqueueJob.enqueue_started?, "Job enqueue didn't start in time"
    assert_equal 1, Resque.size('quick')
  end

  context 'printing schedule' do
    setup do
      Resque::Scheduler.stubs(:log!)
    end

    test 'prints schedule' do
      rufus_scheduler = Rufus::Scheduler.new
      fake_job = rufus_scheduler.at(Time.now + 1, job: true) {}
      Resque::Scheduler.expects(:rufus_scheduler).at_least_once.returns(rufus_scheduler)
      Resque::Scheduler.expects(:log!).with("#{fake_job.opts}\t#{fake_job.last_time}\t")

      Resque::Scheduler.print_schedule
    end
  end
end
