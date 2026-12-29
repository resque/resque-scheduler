# vim:fileencoding=utf-8
require_relative 'test_helper'

require_relative 'server/test_helper'
require 'active_job'

class StaticQueueActiveJob < ActiveJob::Base
  queue_as :reports
end

class ArgumentQueueActiveJob < ActiveJob::Base
  queue_as { "#{arguments.first}_jobs" }
end

class OptionsQueueActiveJob < ActiveJob::Base
  queue_as { arguments.first['queue'] }
end

class RaisingQueueActiveJob < ActiveJob::Base
  queue_as { raise ArgumentError }
end

context 'on GET to /schedule' do
  setup { get '/schedule' }

  test('is 200') { assert last_response.ok? }
end

context 'on GET to /schedule with a numeric every' do
  setup do
    Resque.schedule = {
      'some_ivar_job' => {
        'every' => [30, { 'first_in' => 120 }],
        'class' => 'SomeIvarJob'
      }
    }
    get '/schedule'
  end

  test 'shows the interval in seconds' do
    assert last_response.body.include?('every: 30s (first in 120s)')
  end
end

context 'on GET to /schedule without an explicit queue' do
  setup do
    Resque.schedule = {
      'some_ivar_job' => { 'every' => ['1m'], 'class' => 'SomeIvarJob' },
      'queueless_job' => { 'every' => ['1m'], 'class' => 'SomeJob' },
      'unloaded_job' => { 'every' => ['1m'], 'class' => 'NotLoadedJob' },
      'raising_job' => { 'every' => ['1m'], 'class' => 'RaisingQueueActiveJob' }
    }
    get '/schedule'
  end

  test 'shows the queue from the class and tolerates classes it cannot resolve' do
    assert last_response.ok?
    assert last_response.body.include?('<td>ivar</td>')
    assert last_response.body.include?('NotLoadedJob')
    assert last_response.body.include?('RaisingQueueActiveJob')
    refute last_response.body.include?('<td>false</td>')
  end
end

context 'on GET to /schedule with scheduled jobs' do
  setup do
    Resque::Scheduler.env = 'production'
    Resque.schedule = {
      'some_ivar_job' => {
        'cron' => '* * * * *',
        'class' => 'SomeIvarJob',
        'args' => '/tmp',
        'rails_env' => 'production'
      },
      'some_other_job' => {
        'every' => ['1m', ['1h']],
        'queue' => 'high',
        'custom_job_class' => 'SomeOtherJob',
        'args' => {
          'b' => 'blah'
        }
      },
      'some_fancy_job' => {
        'every' => ['1m'],
        'queue' => 'fancy',
        'class' => 'SomeFancyJob',
        'args' => 'sparkles',
        'rails_env' => 'fancy'
      },
      'shared_env_job' => {
        'cron' => '* * * * *',
        'class' => 'SomeSharedEnvJob',
        'args' => '/tmp',
        'rails_env' => 'fancy, production'
      }
    }
    Resque::Scheduler.load_schedule!
    get '/schedule'
  end

  test('is 200') { assert last_response.ok? }

  test 'see the scheduled job' do
    assert last_response.body.include?('SomeIvarJob')
  end

  test 'include(highlight) jobs for other envs' do
    assert last_response.body.include?('SomeFancyJob')
  end

  test 'includes job used in multiple environments' do
    assert last_response.body.include?('SomeSharedEnvJob')
  end

  test 'allows delete when dynamic' do
    Resque::Scheduler.stubs(:dynamic).returns(true)
    get '/schedule'

    assert last_response.body.include?('value="Delete" class="confirmSubmission"')
  end

  test "doesn't allow delete when static" do
    Resque::Scheduler.stubs(:dynamic).returns(false)
    get '/schedule'

    assert !last_response.body.include?('Delete')
  end
end

context 'on GET to /schedule with markup in the environment and master lock' do
  setup do
    @payload = %q{"><svg onload=alert(1)>}
    Resque.schedule = {}
    Resque::Scheduler.stubs(:env).returns(@payload)
    Resque.redis.set(Resque::Scheduler.master_lock.key, @payload)
  end

  teardown { Resque.redis.del(Resque::Scheduler.master_lock.key) }

  test 'escapes them' do
    get '/schedule'

    assert !last_response.body.include?(@payload)
    assert last_response.body.include?(Rack::Utils.escape_html(@payload))
  end
end

context 'on GET to /schedule with Active Job classes' do
  test 'shows the queue set with queue_as' do
    Resque.schedule = {
      'nightly_report' => { 'cron' => '* * * * *', 'class' => 'StaticQueueActiveJob' }
    }
    get '/schedule'

    assert last_response.body.include?('<td>reports</td>')
  end

  test 'resolves a queue_as block with the scheduled arguments' do
    Resque.schedule = {
      'urgent_mail' => {
        'cron' => '* * * * *', 'class' => 'ArgumentQueueActiveJob', 'args' => ['urgent']
      }
    }
    get '/schedule'

    assert last_response.body.include?('<td>urgent_jobs</td>')
  end

  test 'passes hash arguments to a queue_as block as one argument' do
    Resque.schedule = {
      'bulk_import' => {
        'cron' => '* * * * *', 'class' => 'OptionsQueueActiveJob',
        'args' => { 'queue' => 'bulk' }
      }
    }
    get '/schedule'

    assert last_response.body.include?('<td>bulk</td>')
  end
end

context 'on GET to /delayed' do
  [
    {
      'class' => SomeIvarJob,
      'args' => %w(foo bar),
      't' => 3600
    },
    {
      'class' => SomeFancyJob,
      'args' => [],
      't' => 30
    },
    {
      'class' => FakePHPClass,
      'args' => %w(1 10 100),
      't' => 36_000
    }
  ].each do |job|
    test "is 200 with class #{job['class']}" do
      Resque.enqueue_at(Time.now + job['t'], job['class'], *job['args'])
      get '/delayed'
      assert last_response.ok?
    end

    test "contains link to all schedules for class #{job['class']}" do
      Resque.enqueue_at(Time.now + job['t'], job['class'], *job['args'])
      get '/delayed'
      assert !(last_response.body =~ %r{/delayed/jobs/#{CGI.escape(job['class'].to_s)}}).nil?
    end
  end
end

context 'on GET to /delayed/jobs/:klass' do
  setup do
    @t = Time.now + 3600
    Resque.enqueue_at(@t, SomeIvarJob, 'foo', 'bar')
    get(
      URI('/delayed/jobs/SomeIvarJob?args=' <<
          CGI.escape(%w(foo bar).to_json)).to_s
    )
  end

  test('is 200') { assert last_response.ok? }

  test 'see the scheduled job' do
    formatted_time = @t.strftime('%Y-%m-%d %H:%M:%S %z')
    assert last_response.body.include?(formatted_time),
           "Expected response to include timestamp #{formatted_time}"
  end

  context 'with a namespaced class' do
    setup do
      @t = Time.now + 3600
      module Foo
        class Bar
          def self.queue
            'bar'
          end
        end
      end
      Resque.enqueue_at(@t, Foo::Bar, 'foo', 'bar')
      get(
        URI('/delayed/jobs/Foo::Bar?args=' <<
            CGI.escape(%w(foo bar).to_json)).to_s
      )
    end

    test('is 200') { assert last_response.ok? }

    test 'see the scheduled job' do
      formatted_time = @t.strftime('%Y-%m-%d %H:%M:%S %z')
      assert last_response.body.include?(formatted_time),
             "Expected response to include timestamp #{formatted_time}"
    end
  end
end

module Test
  RESQUE_SCHEDULE = {
    'job_without_params' => {
      'cron' => '* * * * *',
      'class' => 'JobWithoutParams',
      'args' => {
        'host' => 'localhost'
      },
      'rails_env' => 'production'
    },
    'job_with_params' => {
      'every' => '1m',
      'class' => 'JobWithParams',
      'args' => {
        'host' => 'localhost'
      },
      'parameters' => {
        'log_level' => {
          'description' => 'The level of logging',
          'default' => 'warn'
        }
      }
    }
  }.freeze
end

context 'POST /schedule/requeue' do
  setup do
    Resque.schedule = Test::RESQUE_SCHEDULE
    Resque::Scheduler.load_schedule!
  end

  test 'job without params' do
    # Regular jobs without params should redirect to /overview
    job_name = 'job_without_params'
    Resque::Scheduler.stubs(:enqueue_from_config)
                     .once.with(Resque.schedule[job_name], :recurring)

    post '/schedule/requeue', 'job_name' => job_name
    follow_redirect!
    assert_equal 'http://localhost/overview', last_request.url
    assert last_response.ok?
  end

  test 'job with params' do
    # If a job has params defined,
    # it should render the template with a form for the job params
    job_name = 'job_with_params'
    post '/schedule/requeue', 'job_name' => job_name

    assert last_response.ok?, last_response.errors
    assert last_response.body.include?('This job requires parameters')
    assert last_response.body.include?(
      %(<input type="hidden" name="job_name" value="#{job_name}">)
    )

    Resque.schedule[job_name]['parameters'].each do |_param_name, param_config|
      assert last_response.body.include?(
        '<span style="border-bottom:1px dotted;" ' <<
        %[title="#{param_config['description']}">(?)</span>]
      )
      assert last_response.body.include?(
        '<input type="text" name="log_level" ' <<
        %(value="#{param_config['default']}">)
      )
    end
  end
end

context 'POST /schedule/requeue with markup in the job name and parameters' do
  setup do
    @payload = %q{"><svg onload=alert(1)>}
    Resque.schedule = {
      @payload => {
        'every' => '1h',
        'class' => 'SomeIvarJob',
        'parameters' => {
          @payload => { 'description' => @payload, 'default' => @payload }
        }
      }
    }
  end

  teardown { Resque.schedule = {} }

  test 'escapes them' do
    post '/schedule/requeue', 'job_name' => @payload

    assert !last_response.body.include?(@payload)
    assert last_response.body.include?(Rack::Utils.escape_html(@payload))
  end
end

context 'POST /schedule/requeue_with_params' do
  setup do
    Resque.schedule = Test::RESQUE_SCHEDULE
    Resque::Scheduler.load_schedule!
  end

  test 'job with params' do
    job_name = 'job_with_params'
    log_level = 'error'

    job_config = Resque.schedule[job_name]
    args = job_config['args'].merge('log_level' => log_level)
    job_config = job_config.merge('args' => args)

    Resque::Scheduler.stubs(:enqueue_from_config).once.with(job_config, :recurring)

    post '/schedule/requeue_with_params',
         'job_name' => job_name,
         'log_level' => log_level

    follow_redirect!
    assert_equal 'http://localhost/overview', last_request.url

    assert last_response.ok?, last_response.errors
  end
end

context 'on POST to /delayed/search' do
  setup do
    t = Time.now + 60
    Resque.enqueue_at(t, SomeIvarJob, 'string arg')
    Resque.enqueue(SomeQuickJob)
  end

  test 'should find matching scheduled job' do
    post '/delayed/search', 'search' => 'ivar'
    assert last_response.status == 200
    assert last_response.body.include?('SomeIvarJob')
  end

  test 'the form should encode string params' do
    post '/delayed/search', 'search' => 'ivar'
    assert_match('value="[&quot;string arg&quot;]', last_response.body)
  end

  test 'should find matching queued job' do
    post '/delayed/search', 'search' => 'quick'
    assert last_response.status == 200
    assert last_response.body.include?('SomeQuickJob')
  end

  test 'should find matching working job' do
    worker = Resque::Worker.new(:busy)
    worker.register_worker
    worker.working_on(Resque::Job.new('busy', 'class' => 'SomeBusyJob', 'args' => []))

    post '/delayed/search', 'search' => 'busy'
    working = last_response.body[/<h1>Working jobs<\/h1>.*/m]
    assert working.include?('SomeBusyJob')
  ensure
    worker.done_working
    worker.unregister_worker
  end

  test 'should find jobs by args when searching args' do
    post '/delayed/search', 'search' => 'STRING', 'search_args' => 'checked'
    assert last_response.body.include?('SomeIvarJob')
    assert !last_response.body.include?('SomeQuickJob')
  end

  test 'should not match args when searching class names' do
    post '/delayed/search', 'search' => 'string'
    assert !last_response.body.include?('SomeIvarJob')
  end

  test 'should not fail without a search term' do
    post '/delayed/search'
    assert last_response.ok?
  end

  test 'should escape XSS attempt' do
    post '/delayed/search', 'search' => '"><script>alert(document.cookie);</script>"'
    assert !last_response.body.include?('<script>alert(document.cookie);</script>')
  end
end

context 'with markup in a job class and queue name' do
  setup do
    @payload = %q{"><svg onload=alert(1)>}
    @timestamp = Time.now.to_i + 3600
    Resque.enqueue_at_with_queue(@payload, @timestamp, @payload, 'arg')
    Resque.push(@payload, 'class' => @payload, 'args' => [])
  end

  teardown do
    Resque.reset_delayed_queue
    Resque.remove_queue(@payload)
  end

  test 'search results escape them' do
    post '/delayed/search', 'search' => 'svg'

    assert !last_response.body.include?(@payload)
    assert last_response.body.include?(Rack::Utils.escape_html(@payload))
  end

  test 'the delayed timestamp page escapes them' do
    get "/delayed/#{@timestamp}"

    assert !last_response.body.include?(@payload)
    assert last_response.body.include?(Rack::Utils.escape_html(@payload))
  end
end

context 'on POST to /delayed/cancel_now' do
  setup do
    Resque.reset_delayed_queue
    Resque.enqueue_at(Time.now + 10, SomeIvarJob, 'arg')
    Resque.enqueue_at(Time.now + 100, SomeQuickJob)
  end

  test 'removes the specified job' do
    job_timestamp, *remaining = Resque.delayed_queue_peek(0, 10)
    assert_equal 1, remaining.size

    post '/delayed/cancel_now',
         'timestamp' => job_timestamp,
         'klass'     => SomeIvarJob.name,
         'args'      => Resque.encode(['arg'])

    assert_equal 302, last_response.status
    assert_equal remaining, Resque.delayed_queue_peek(0, 10)
  end

  test 'removes a job enqueued with an explicit queue' do
    timestamp = Time.now + 50
    Resque.enqueue_at_with_queue('elsewhere', timestamp, SomeIvarJob, 'arg')

    post '/delayed/search', 'search' => 'ivar'
    assert last_response.body.include?('name="queue" value="elsewhere"')

    post '/delayed/cancel_now',
         'timestamp' => timestamp.to_i,
         'klass'     => SomeIvarJob.name,
         'queue'     => 'elsewhere',
         'args'      => Resque.encode(['arg'])

    assert_equal 0, Resque.delayed_timestamp_size(timestamp)
  end

  test 'does not remove the job if the params do not match' do
    timestamps = Resque.delayed_queue_peek(0, 10)

    post '/delayed/cancel_now',
         'timestamp' => timestamps.first,
         'klass'     => SomeIvarJob.name

    assert_equal 302, last_response.status
    assert_equal timestamps, Resque.delayed_queue_peek(0, 10)
  end

  test 'rejects an unknown class or invalid args' do
    [%w(NoSuchJob []), %w(SomeIvarJob {oops)].each do |klass, args|
      post '/delayed/cancel_now', 'klass' => klass, 'args' => args
      assert_equal 400, last_response.status
    end
  end

  test 'redirects to overview' do
    post '/delayed/cancel_now'
    assert last_response.status == 302
    assert last_response.location.include? '/delayed'
  end
end

context 'on POST to /delayed/clear' do
  setup { post '/delayed/clear' }

  test 'redirects to delayed' do
    assert last_response.status == 302
    assert last_response.location.include? '/delayed'
  end
end

context 'on POST to /delayed/queue_now' do
  setup { post '/delayed/queue_now', timestamp: 0 }

  test 'returns ok status' do
    assert last_response.status == 200
  end
end

context 'on GET to /delayed/:timestamp' do
  setup { get '/delayed/1234567890' }

  test 'shows delayed_timestamp view' do
    assert last_response.status == 200
  end
end

context 'with malformed entries in Redis' do
  setup do
    Resque.data_store.redis.flushall
    @timestamp = Time.now.to_i + 3600
  end

  teardown do
    Resque.data_store.redis.flushall
    Resque.schedule = {}
  end

  ['{<oops', '"<oops"', '{"class":5,"args":[]}', '{"args":[]}'].each do |entry|
    test "the delayed pages show #{entry}" do
      Resque.redis.rpush("delayed:#{@timestamp}", entry)
      Resque.redis.zadd(:delayed_queue_schedule, @timestamp, @timestamp)

      get '/delayed'
      assert last_response.ok?
      get "/delayed/#{@timestamp}"
      assert last_response.ok?
      post '/delayed/search', 'search' => ''
      assert last_response.ok?
      refute last_response.body.include?('<oops')
      assert last_response.body.include?('&lt;oops') if entry.include?('<oops')
    end
  end

  test 'queue now removes an entry that is not JSON' do
    Resque.redis.rpush("delayed:#{@timestamp}", '{oops')
    post '/delayed/queue_now', 'timestamp' => @timestamp

    assert_equal 0, Resque.delayed_timestamp_size(@timestamp)
    refute last_response.body.include?('Unable to remove item')
  end

  test 'the schedule page shows the other schedules' do
    Resque.redis.hset(:persistent_schedules, 'not_json', '{oops')
    Resque.schedule = {
      'odd_env' => {
        'class' => 'SomeIvarJob', 'every' => %w(1h oops), 'rails_env' => %w(test)
      }
    }
    get '/schedule'

    assert last_response.ok?
    assert last_response.body.include?('odd_env')
  end
end

context 'DELETE /schedule when dynamic' do
  setup do
    Resque.schedule = Test::RESQUE_SCHEDULE
    Resque::Scheduler.load_schedule!
    Resque::Scheduler.stubs(:dynamic).returns(true)
  end

  test 'redirects to schedule page' do
    delete '/schedule', job_name: 'job_with_params'

    status = last_response.status
    redirect_location = last_response.original_headers['Location']
    response_status_msg = "Expected response to be a 302, but was a #{status}."
    redirect_msg = "Redirect to #{redirect_location} instead of /schedule."

    assert status == 302, response_status_msg
    assert_match %r{/schedule/?$}, redirect_location, redirect_msg
  end

  test 'does not show the deleted job' do
    delete '/schedule', job_name: 'job_with_params'
    follow_redirect!

    msg = 'The job should not have been shown on the /schedule page.'
    assert !last_response.body.include?('job_with_params'), msg
  end

  test 'removes job from redis' do
    delete '/schedule', job_name: 'job_with_params'

    msg = 'The job was not deleted from redis.'
    assert_nil Resque.fetch_schedule('job_with_params'), msg
  end
end

context 'DELETE /schedule when static' do
  setup do
    Resque.schedule = Test::RESQUE_SCHEDULE
    Resque::Scheduler.load_schedule!
    Resque::Scheduler.stubs(:dynamic).returns(false)
  end

  test 'does not remove the job from the UI' do
    delete '/schedule', job_name: 'job_with_params'
    follow_redirect!

    msg = 'The job should not have been removed from the /schedule page.'
    assert last_response.body.include?('job_with_params'), msg
  end

  test 'does not remove job from redis' do
    delete '/schedule', job_name: 'job_with_params'

    msg = 'The job should not have been deleted from redis.'
    assert Resque.fetch_schedule('job_with_params'), msg
  end
end
