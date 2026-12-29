# vim:fileencoding=utf-8
require 'resque-scheduler'
require 'resque/server'
require 'tilt/erb'
require 'json'

# Extend Resque::Server to add tabs
module Resque
  module Scheduler
    module Server
      TIMESTAMP_FORMAT = '%Y-%m-%d %H:%M:%S %z'.freeze

      unless defined?(::Resque::Scheduler::Server::VIEW_PATH)
        VIEW_PATH = File.join(File.dirname(__FILE__), 'server', 'views')
      end

      def self.included(base)
        base.class_eval do
          helpers { include HelperMethods }
          include ServerMethods

          get('/schedule') { schedule }
          post('/schedule/requeue') { schedule_requeue }
          post('/schedule/requeue_with_params') do
            schedule_requeue_with_params
          end
          delete('/schedule') { delete_schedule }
          get('/delayed') { delayed }
          get('/delayed/jobs/:klass') { delayed_jobs_klass }
          post('/delayed/search') { delayed_search }
          get('/delayed/:timestamp') { delayed_timestamp }
          post('/delayed/queue_now') { delayed_queue_now }
          post('/delayed/cancel_now') { delayed_cancel_now }
          post('/delayed/clear') { delayed_clear }
        end
      end

      module ServerMethods
        def schedule
          Resque.reload_schedule! if Resque::Scheduler.dynamic
          erb scheduler_template('scheduler')
        end

        def schedule_requeue
          @job_name = params['job_name'] || params[:job_name]
          config = Resque.schedule[@job_name]
          @parameters = config['parameters'] || config[:parameters]
          if @parameters
            erb scheduler_template('requeue-params')
          else
            Resque::Scheduler.enqueue_from_config(config, :recurring)
            redirect u('/overview')
          end
        end

        def schedule_requeue_with_params
          job_name = params['job_name'] || params[:job_name]
          config = Resque.schedule[job_name]
          # Build args hash from post data (removing the job name)
          submitted_args = params.reject do |key, _value|
            key == 'job_name' || key == :job_name
          end

          # Merge constructed args hash with existing args hash for
          # the job, if it exists
          config_args = config['args'] || config[:args] || {}
          config_args = config_args.merge(submitted_args)

          # Insert the args hash into config and queue the resque job
          config = config.merge('args' => config_args)
          Resque::Scheduler.enqueue_from_config(config, :recurring)
          redirect u('/overview')
        end

        def delete_schedule
          if Resque::Scheduler.dynamic
            job_name = params['job_name'] || params[:job_name]
            Resque.remove_schedule(job_name)
          end
          redirect u('/schedule')
        end

        def delayed
          erb scheduler_template('delayed')
        end

        def delayed_jobs_klass
          begin
            klass = Resque::Scheduler::Util.constantize(params[:klass])
            args_param = params[:args] || params['args']
            @args = args_param ? JSON.parse(URI.decode_www_form_component(args_param)) : []
            @timestamps = Resque.scheduled_at(klass, *@args)
          rescue
            @args = []
            @timestamps = []
          end

          erb scheduler_template('delayed_schedules')
        end

        def delayed_search
          field = params[:search_args] == 'checked' ? 'args' : 'class'
          @jobs = find_job(params[:search].to_s, field)
          erb scheduler_template('search')
        end

        def delayed_timestamp
          erb scheduler_template('delayed_timestamp')
        end

        def delayed_queue_now
          timestamp = params['timestamp'].to_i
          formatted_time = Time.at(timestamp).strftime(
            ::Resque::Scheduler::Server::TIMESTAMP_FORMAT
          )

          if timestamp > 0
            unless Resque::Scheduler.enqueue_next_item(timestamp)
              @error_message = "Unable to remove item at #{formatted_time}"
            end
          else
            @error_message = "Incorrect timestamp #{formatted_time}"
          end

          erb scheduler_template('delayed')
        end

        def delayed_cancel_now
          klass = params['klass']
          begin
            queue = params['queue'] ||
                    Resque.queue_from_class(Resque::Scheduler::Util.constantize(klass))
            args = Resque.decode params['args']
          rescue NameError, Resque::Helpers::DecodeException
            halt 400, 'Invalid job'
          end
          Resque.remove_delayed_in_queue_from_timestamp(
            params['timestamp'], klass, queue, *args
          )
          redirect u('/delayed')
        end

        def delayed_clear
          Resque.reset_delayed_queue
          redirect u('delayed')
        end
      end

      module HelperMethods
        def format_time(t)
          t.strftime(::Resque::Scheduler::Server::TIMESTAMP_FORMAT)
        end

        def show_job_arguments(args)
          Array(args).map(&:inspect).join("\n")
        end

        def queue_from_class_name(class_name, args = nil)
          klass = Resque::Scheduler::Util.constantize(class_name)
          if Resque::Scheduler::Util.active_job_class?(klass)
            # Active Job resolves queue_as blocks per job, with its arguments.
            params = args.is_a?(Hash) ? [args] : Array(args)
            return klass.new(*params).queue_name
          end

          Resque.queue_from_class(klass) || nil
        rescue StandardError
          nil
        end

        # An entry that isn't a job is shown as is in place of the class.
        def peek_delayed_jobs(timestamp, start, count)
          key = "delayed:#{timestamp.to_i}"
          Resque.redis.lrange(key, start, start + count - 1).map do |entry|
            job = begin
              Resque.decode(entry)
            rescue Resque::Helpers::DecodeException
              nil
            end
            job = { 'class' => entry } unless job.is_a?(Hash)
            job.merge('class' => job['class'].to_s)
          end
        end

        def find_job(term, field = 'class')
          term = term.downcase
          matches = ->(job) { job[field].to_s.downcase.include?(term) }
          results = working_jobs_matching(matches)

          dels = delayed_jobs_for_worker(term)
          results += dels.select do |j|
            matches.call(j) && j.merge!('where_at' => 'delayed')
          end

          Resque.queues.each do |queue|
            queued = Resque.peek(queue, 0, Resque.size(queue))
            queued = [queued] unless queued.is_a?(Array)
            results += queued.select do |j|
              matches.call(j) &&
                j.merge!('queue' => queue, 'where_at' => 'queued')
            end
          end

          results
        end

        def schedule_interval(config)
          if config['every']
            schedule_interval_every(config['every'])
          elsif config['cron']
            'cron: ' + config['cron'].to_s
          else
            'Not currently scheduled'
          end
        end

        def schedule_interval_every(every)
          every = [*every]
          s = 'every: ' << "#{every.first}#{'s' if every.first.is_a?(Numeric)}"

          return s unless every.last.is_a?(Hash)

          s << ' ('
          meta = every.last.map do |key, value|
            "#{key.to_s.tr('_', ' ')} #{value}#{'s' if value.is_a?(Numeric)}"
          end
          s << meta.join(', ') << ')'
        end

        def schedule_class(config)
          if config['class'].nil? && !config['custom_job_class'].nil?
            config['custom_job_class']
          else
            config['class']
          end
        end

        def scheduler_template(name)
          File.read(
            File.expand_path("../server/views/#{name}.erb", __FILE__)
          )
        end

        def scheduled_in_this_env?(name)
          return true if rails_env(name).nil?
          Resque::Scheduler.env_matches?(rails_env(name))
        end

        def rails_env(name)
          Resque.schedule[name]['rails_env'] || Resque.schedule[name]['env']
        end

        def scheduler_view(filename, options = {}, locals = {})
          source = File.read(File.join(VIEW_PATH, "#{filename}.erb"))
          erb source, options, locals
        end

        private

        def working_jobs_matching(matches)
          jobs = [*Resque.working].map(&:job)
          jobs.select { |j| j['payload'] && matches.call(j['payload']) }.map do |j|
            j['payload'].merge('queue' => j['queue'], 'where_at' => 'working')
          end
        end

        def delayed_jobs_for_worker(_worker)
          [].tap do |dels|
            schedule_size = Resque.delayed_queue_schedule_size
            Resque.delayed_queue_peek(0, schedule_size).each do |d|
              peek_delayed_jobs(d, 0, Resque.delayed_timestamp_size(d)).each do |j|
                dels << j.merge!('timestamp' => d)
              end
            end
          end
        end
      end
    end
  end
end

Resque::Server.tabs << 'Schedule'
Resque::Server.tabs << 'Delayed'

Resque::Server.class_eval do
  include Resque::Scheduler::Server
end
