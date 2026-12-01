# typed: strict
# frozen_string_literal: true

require "fileutils"
require "io/wait"
require "utils/shell"

module Utils
  # Multi-connection file downloads using `aria2c` when available.
  module Aria2c
    extend T::Helpers

    requires_ancestor { Kernel }

    DEFAULT_CONNECTIONS = 4
    # `aria2c` caps `--max-connection-per-server` at 16.
    MAX_CONNECTIONS = 16
    MIN_SPLIT_SIZE = "1M"
    MAX_TRIES = 3
    RETRY_WAIT_SECONDS = 2
    CONNECT_TIMEOUT_SECONDS = 15
    IO_TIMEOUT_SECONDS = 30
    MAX_ARIA2C_TIMEOUT_SECONDS = 600
    AUTO_SAVE_INTERVAL_SECONDS = 5
    LOWEST_SPEED_LIMIT_BYTES = 100
    SUPPORTED_SCHEMES = %w[http:// https:// ftp://].freeze
    PROXY_ENV_PAIRS = T.let({
      "https_proxy" => "HTTPS_PROXY",
      "ftp_proxy"   => "FTP_PROXY",
      "all_proxy"   => "ALL_PROXY",
    }.freeze, T::Hash[String, String])
    PROGRESS_SUMMARY_INTERVAL_SECONDS = 1
    PROGRESS_LINE_PATTERN = %r{\[#[0-9a-f]+\s+(\d+)B/(\d+)B}
    PROGRESS_BUFFER_LIMIT = 4096
    PROGRESS_READ_CHUNK_SIZE = 4096
    NO_PROGRESS_TIMEOUT = 60
    POLL_INTERVAL = 0.2
    TERMINATE_GRACE_PERIOD = 1.0
    private_constant :DEFAULT_CONNECTIONS, :MAX_CONNECTIONS, :MIN_SPLIT_SIZE,
                     :MAX_TRIES, :RETRY_WAIT_SECONDS, :CONNECT_TIMEOUT_SECONDS,
                     :IO_TIMEOUT_SECONDS, :MAX_ARIA2C_TIMEOUT_SECONDS,
                     :AUTO_SAVE_INTERVAL_SECONDS, :LOWEST_SPEED_LIMIT_BYTES,
                     :SUPPORTED_SCHEMES, :PROXY_ENV_PAIRS,
                     :PROGRESS_SUMMARY_INTERVAL_SECONDS, :PROGRESS_LINE_PATTERN,
                     :PROGRESS_BUFFER_LIMIT, :PROGRESS_READ_CHUNK_SIZE,
                     :NO_PROGRESS_TIMEOUT, :POLL_INTERVAL, :TERMINATE_GRACE_PERIOD

    module_function

    sig { returns(T.nilable(Pathname)) }
    def executable
      [
        HOMEBREW_PREFIX/"opt/aria2/bin/aria2c",
        HOMEBREW_PREFIX/"bin/aria2c",
        Utils::Shell.which("aria2c"),
        Utils::Shell.which("aria2c", ORIGINAL_PATHS),
      ].compact.find { |path| path.file? && path.executable? }
    end

    sig { params(path: T.any(Pathname, String)).returns(Pathname) }
    def control_file(path)
      Pathname.new("#{path}.aria2")
    end

    sig { returns(Integer) }
    def connections
      value = Homebrew::EnvConfig.aria2c_connections.to_i
      value.positive? ? value.clamp(1, MAX_CONNECTIONS) : DEFAULT_CONNECTIONS
    end

    sig {
      params(
        url:                 String,
        to:                  T.any(Pathname, String),
        timeout:             T.nilable(T.any(Integer, Float)),
        expected_size:       T.nilable(Integer),
        allow_unknown_size:  T::Boolean,
        last_modified:       T.nilable(Time),
        headers:             T::Array[String],
        cookies:             T.nilable(T::Hash[T.any(String, Symbol), String]),
        referer:             T.nilable(String),
        user:                T.nilable(String),
        user_agent:          T.nilable(T.any(String, Symbol)),
        quiet:               T::Boolean,
        verbose:             T::Boolean,
        no_progress_timeout: T.any(Integer, Float),
        on_progress:         T.nilable(T.proc.params(fetched: Integer, total: T.nilable(Integer)).void),
      ).returns(T::Boolean)
    }
    def download(
      url,
      to:,
      timeout: nil,
      expected_size: nil,
      allow_unknown_size: false,
      last_modified: nil,
      headers: [],
      cookies: nil,
      referer: nil,
      user: nil,
      user_agent: nil,
      quiet: false,
      verbose: false,
      no_progress_timeout: NO_PROGRESS_TIMEOUT,
      on_progress: nil
    )
      destination = Pathname(to)
      control = control_file(destination)

      aria2c = eligible_executable(
        url:, expected_size:, allow_unknown_size:, headers:, cookies:, user:, user_agent:,
      )
      if aria2c.nil?
        discard_aria2c_partial(destination, control)
        return false
      end

      destination.dirname.mkpath
      if destination.exist? && !control.exist?
        # Preserve non-empty contiguous `curl` partials so retries can resume via `--continue-at -`.
        return false if destination.size?

        FileUtils.rm_f(destination)
      end

      show_output = !quiet && $stdout.tty?
      capture_progress = if on_progress
        !show_output
      else
        false
      end
      args = build_args(
        url:,
        destination:,
        timeout:,
        referer:,
        user_agent:       resolve_user_agent(user_agent),
        show_output:,
        verbose:,
        capture_progress:,
      )

      succeeded = run_process(
        aria2c,
        args:,
        env:                 proxy_env_overrides,
        destination:,
        show_output:,
        show_error:          verbose && !quiet,
        timeout:,
        no_progress_timeout:,
        on_progress:         capture_progress ? on_progress : nil,
      )

      if succeeded && destination.exist? && !control.exist? &&
         (expected_size.nil? || destination.size == expected_size)
        FileUtils.touch(destination, mtime: last_modified) if last_modified
        return true
      end

      # Remove sparse partial output before falling back so `curl --continue-at -` cannot corrupt it.
      FileUtils.rm_f([destination, control])
      false
    rescue Timeout::Error
      FileUtils.rm_f([destination, control]) if destination && control
      raise
    end

    sig {
      params(
        url:                String,
        expected_size:      T.nilable(Integer),
        allow_unknown_size: T::Boolean,
        headers:            T::Array[String],
        cookies:            T.nilable(T::Hash[T.any(String, Symbol), String]),
        user:               T.nilable(String),
        user_agent:         T.nilable(T.any(String, Symbol)),
      ).returns(T.nilable(Pathname))
    }
    def eligible_executable(url:, expected_size:, allow_unknown_size:, headers:, cookies:, user:, user_agent:)
      return if Homebrew::EnvConfig.no_aria2c?
      return if Homebrew::EnvConfig.curlrc.present?
      return if Homebrew::EnvConfig.no_insecure_redirect?
      return if user.present?
      return if user_agent == :curl
      # `aria2c` forwards `--header` across cross-host redirects and has no `--max-redirect=0`
      # or stdin header support, so keep custom-header and cookie requests on `curl`.
      return if headers.present? || cookies.present?
      return if expected_size && !expected_size.positive?
      return if expected_size.nil? && !allow_unknown_size
      return unless url.start_with?(*SUPPORTED_SCHEMES)
      return if url.include?(EnvSensitive::DEFERRED_PLACEHOLDER_PREFIX)
      return if unsupported_proxy?(url)

      executable
    end
    private_class_method :eligible_executable

    sig { params(value: String).returns(T::Boolean) }
    def supported_proxy_value?(value)
      # `aria2c` only enforces lowercase `http://` or bare `host:port` proxies;
      # it silently bypasses `socks*://`/`HTTP://` and downgrades `https://` to plain HTTP.
      value.exclude?("://") || value.start_with?("http://")
    end
    private_class_method :supported_proxy_value?

    sig { params(scheme: String).returns(T.nilable(String)) }
    def effective_proxy(scheme)
      candidates = case scheme
      when "http"
        %w[http_proxy all_proxy ALL_PROXY]
      when "https"
        %w[https_proxy HTTPS_PROXY all_proxy ALL_PROXY]
      when "ftp"
        %w[ftp_proxy FTP_PROXY all_proxy ALL_PROXY]
      else
        []
      end

      candidates.each do |var|
        value = ENV.fetch(var, nil)
        return value if value.present?
      end
      nil
    end
    private_class_method :effective_proxy

    sig { params(url: String).returns(T::Boolean) }
    def unsupported_proxy?(url)
      schemes = if url.start_with?("http://", "https://")
        %w[http https]
      elsif url.start_with?("ftp://")
        %w[ftp]
      else
        []
      end

      schemes.any? do |scheme|
        proxy = effective_proxy(scheme)
        proxy.present? && !supported_proxy_value?(proxy)
      end
    end
    private_class_method :unsupported_proxy?

    sig { returns(T::Hash[String, T.nilable(String)]) }
    def proxy_env_overrides
      env = T.let({}, T::Hash[String, T.nilable(String)])
      http_proxy = ENV.fetch("http_proxy", nil)
      env["http_proxy"] = nil if http_proxy.present? && !supported_proxy_value?(http_proxy)
      PROXY_ENV_PAIRS.each do |lower, upper|
        lower_val = ENV.fetch(lower, nil)
        if lower_val.present?
          env[lower] = nil unless supported_proxy_value?(lower_val)
          next
        end

        upper_val = ENV.fetch(upper, nil)
        env[lower] = upper_val if upper_val.present? && supported_proxy_value?(upper_val)
      end
      env
    end
    private_class_method :proxy_env_overrides

    sig { params(destination: Pathname, control: Pathname).void }
    def discard_aria2c_partial(destination, control)
      # Only remove partials owned by `aria2c` (paired with `.aria2`) so contiguous `curl` partials remain resumable.
      FileUtils.rm_f([destination, control]) if control.exist?
    end
    private_class_method :discard_aria2c_partial

    sig {
      params(
        aria2c:              Pathname,
        args:                T::Array[String],
        env:                 T::Hash[String, T.nilable(String)],
        destination:         Pathname,
        show_output:         T::Boolean,
        show_error:          T::Boolean,
        timeout:             T.nilable(T.any(Integer, Float)),
        no_progress_timeout: T.any(Integer, Float),
        on_progress:         T.nilable(T.proc.params(fetched: Integer, total: T.nilable(Integer)).void),
      ).returns(T::Boolean)
    }
    def run_process(
      aria2c,
      args:,
      env:,
      destination:,
      show_output:,
      show_error:,
      timeout:,
      no_progress_timeout:,
      on_progress: nil
    )
      # Keep `aria2c` in the foreground group when writing directly to a TTY to avoid `SIGTTOU` under `stty tostop`.
      pgroup = !show_output
      pipe_r, pipe_w = IO.pipe if on_progress
      pipe_r&.set_encoding(Encoding::BINARY)
      pid = begin
        Process.spawn(
          env,
          aria2c.to_s,
          *args,
          pgroup:,
          in:     File::NULL,
          out:    pipe_w || (show_output ? :out : File::NULL),
          err:    show_error ? :err : File::NULL,
        )
      rescue SystemCallError
        nil
      ensure
        pipe_w&.close
      end
      if pid.nil?
        pipe_r&.close
        return false
      end

      reaped = T.let(false, T::Boolean)
      progress_buffer = String.new(encoding: Encoding::BINARY)
      begin
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        deadline = now + timeout if timeout
        last_progress_at = now
        last_progress = progress_snapshot(destination)
        last_reported_bytes = T.let(0, Integer)

        loop do
          reported_bytes = drain_progress_pipe(pipe_r, progress_buffer, on_progress)
          _, status = Process.waitpid2(pid, Process::WNOHANG)
          if status
            reaped = true
            drain_progress_pipe(pipe_r, progress_buffer, on_progress)
            return status.success? == true
          end

          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if deadline && now >= deadline
            terminate_process(pid, pgroup:)
            reaped = true
            raise Timeout::Error, "execution expired"
          end

          snapshot = progress_snapshot(destination)
          if (reported_bytes && reported_bytes > last_reported_bytes) || snapshot != last_progress
            last_reported_bytes = reported_bytes if reported_bytes && reported_bytes > last_reported_bytes
            last_progress = snapshot
            last_progress_at = now
          elsif now - last_progress_at >= no_progress_timeout
            terminate_process(pid, pgroup:)
            reaped = true
            return false
          end

          wait_time = if deadline
            (deadline - now).clamp(0.0, POLL_INTERVAL)
          else
            POLL_INTERVAL
          end
          if pipe_r && !pipe_r.closed?
            pipe_r.wait_readable(wait_time)
          else
            sleep wait_time
          end
        end
      rescue Interrupt
        # On a foreground TTY (`!pgroup`), Ctrl-C already sends SIGINT to `aria2c`;
        # avoid a second SIGINT that forces shutdown before `.aria2` flushes.
        terminate_process(pid, signal: pgroup ? "INT" : nil, pgroup:)
        reaped = true
        raise
      ensure
        terminate_process(pid, pgroup:) unless reaped
        pipe_r&.close unless pipe_r&.closed?
        $stdout.puts if show_output && !show_error
      end
    end
    private_class_method :run_process

    sig {
      params(
        pipe_r:      T.nilable(IO),
        buffer:      String,
        on_progress: T.nilable(T.proc.params(fetched: Integer, total: T.nilable(Integer)).void),
      ).returns(T.nilable(Integer))
    }
    def drain_progress_pipe(pipe_r, buffer, on_progress)
      return if pipe_r.nil? || pipe_r.closed? || on_progress.nil?

      eof = T.let(false, T::Boolean)
      loop do
        buffer << pipe_r.read_nonblock(PROGRESS_READ_CHUNK_SIZE)
      rescue IO::WaitReadable
        break
      rescue IOError
        eof = true
        pipe_r.close unless pipe_r.closed?
        break
      end

      latest = T.let(nil, T.nilable(Integer))
      while (newline = buffer.index("\n"))
        line = buffer.slice!(0, newline + 1)
        next if line.nil?

        line_progress = parse_progress_line(line)
        next if line_progress.nil?

        latest, line_total = line_progress
        on_progress.call(latest, line_total)
      end

      if eof && !buffer.empty?
        if (tail_progress = parse_progress_line(buffer))
          latest, tail_total = tail_progress
          on_progress.call(latest, tail_total)
        end
        buffer.clear
      elsif buffer.bytesize > PROGRESS_BUFFER_LIMIT
        tail = buffer.byteslice(-256, 256)
        buffer.replace(tail || "")
      end

      latest
    end
    private_class_method :drain_progress_pipe

    sig { params(line: String).returns(T.nilable([Integer, T.nilable(Integer)])) }
    def parse_progress_line(line)
      match = PROGRESS_LINE_PATTERN.match(line)
      return if match.nil?

      fetched_str = match[1]
      total_str = match[2]
      return if fetched_str.nil? || total_str.nil?

      total = total_str.to_i
      [fetched_str.to_i, total.positive? ? total : nil]
    end
    private_class_method :parse_progress_line

    sig { params(path: Pathname).returns(T.nilable([T.nilable(Integer), Integer, Time])) }
    def progress_snapshot(path)
      stat = File.stat(path)
      [stat.blocks, stat.size, stat.mtime]
    rescue Errno::ENOENT
      nil
    end
    private_class_method :progress_snapshot

    sig { params(pid: Integer, signal: T.nilable(String), pgroup: T::Boolean).void }
    def terminate_process(pid, signal: "TERM", pgroup: false)
      kill_process(pid, signal, pgroup:) if signal
      grace_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + TERMINATE_GRACE_PERIOD
      begin
        loop do
          return if Process.waitpid2(pid, Process::WNOHANG)
          break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= grace_deadline

          sleep 0.05
        end
      rescue Interrupt
        # Escalate immediately so a worker cancellation cannot leave `aria2c` writing past `DownloadLock#unlock`.
      end
      kill_process(pid, "KILL", pgroup:)
      begin
        Process.waitpid2(pid)
      rescue Interrupt
        retry
      end
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
    private_class_method :terminate_process

    sig { params(pid: Integer, signal: String, pgroup: T::Boolean).void }
    def kill_process(pid, signal, pgroup:)
      Process.kill(signal, pgroup ? -pid : pid)
    rescue Errno::ESRCH
      Process.kill(signal, pid) if pgroup
    end
    private_class_method :kill_process

    sig {
      params(
        url:              String,
        destination:      Pathname,
        timeout:          T.nilable(T.any(Integer, Float)),
        referer:          T.nilable(String),
        user_agent:       String,
        show_output:      T::Boolean,
        verbose:          T::Boolean,
        capture_progress: T::Boolean,
      ).returns(T::Array[String])
    }
    def build_args(url:, destination:, timeout:, referer:, user_agent:, show_output:, verbose:, capture_progress:)
      conns = connections.to_s
      connect_timeout = CONNECT_TIMEOUT_SECONDS
      io_timeout = IO_TIMEOUT_SECONDS
      if timeout
        clamped = timeout.to_i.clamp(1, MAX_ARIA2C_TIMEOUT_SECONDS)
        connect_timeout = [connect_timeout, clamped].min
        io_timeout = [io_timeout, clamped].min
      end

      args = [
        "--no-conf=true",
        "--no-netrc=true",
        "--check-certificate=true",
        "--file-allocation=none",
        "--disk-cache=0",
        "--auto-save-interval=#{AUTO_SAVE_INTERVAL_SECONDS}",
        "--allow-overwrite=true",
        "--auto-file-renaming=false",
        "--continue=true",
        "--remote-time=true",
        "--http-accept-gzip=false",
        "--follow-metalink=false",
        "--follow-torrent=false",
        "--parameterized-uri=false",
        "--download-result=hide",
        "--max-connection-per-server=#{conns}",
        "--split=#{conns}",
        "--min-split-size=#{MIN_SPLIT_SIZE}",
        "--max-tries=#{MAX_TRIES}",
        "--retry-wait=#{RETRY_WAIT_SECONDS}",
        "--connect-timeout=#{connect_timeout}",
        "--timeout=#{io_timeout}",
        "--lowest-speed-limit=#{LOWEST_SPEED_LIMIT_BYTES}",
        "--user-agent=#{user_agent}",
        "--header=Accept-Language: en",
      ]

      ssl_cert_file = ENV.fetch("SSL_CERT_FILE", nil)
      args << "--ca-certificate=#{ssl_cert_file}" if ssl_cert_file.present?
      args << "--referer=#{referer}" if referer.present?

      if capture_progress
        args.push(
          "--show-console-readout=false",
          "--human-readable=false",
          "--enable-color=false",
          "--console-log-level=error",
          "--summary-interval=#{PROGRESS_SUMMARY_INTERVAL_SECONDS}",
        )
      elsif !show_output
        args << "--quiet=true"
      elsif verbose
        args << "--console-log-level=info" << "--summary-interval=5"
      else
        args << "--console-log-level=error" << "--summary-interval=0"
      end

      args << "--dir=#{destination.dirname}" << "--out=#{destination.basename}" << "--" << url
    end
    private_class_method :build_args

    sig { params(user_agent: T.nilable(T.any(String, Symbol))).returns(String) }
    def resolve_user_agent(user_agent)
      case user_agent
      when :browser, :fake
        HOMEBREW_USER_AGENT_FAKE_SAFARI
      when :default, nil
        HOMEBREW_USER_AGENT_CURL
      when String
        user_agent
      else
        raise TypeError, ":user_agent must be :browser/:fake, :default, :curl, or a String"
      end
    end
    private_class_method :resolve_user_agent
  end
end
