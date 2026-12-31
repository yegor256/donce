# frozen_string_literal: true

# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Yegor Bugayenko
# SPDX-License-Identifier: MIT

require 'open3'
require 'qbash'
require 'timeout'

# qbash's block form stops the command on return and does not drain stderr.
# Keep the deadline inside popen3 so its implicit wait happens after the kill.
class Kernel::DonceCli
  def initialize(timeout, stdout, stderr)
    @timeout = timeout
    @stdout = stdout
    @stderr = stderr
  end

  def call(cmd, env: {}, check: true, level: :debug, limit: @timeout)
    env.each { |k, v| raise(ArgumentError, "env[#{k}] is nil") if v.nil? }
    start = Time.now
    buf = +''
    status =
      Open3.popen3(env.transform_values(&:to_s), '/bin/bash', '-c', cmd, pgroup: true) do |input, out, err, wait|
        input.close
        collect(cmd, wait, out, err, buf, level, limit)
      end
    if check && !status.success?
      raise(StandardError, "The command '#{cmd}' failed (#{reason(status)}) in #{start.ago}\n#{buf}")
    end
    check ? buf : [buf, status.exitstatus || (128 + status.termsig)]
  end

  # Attempt every cleanup command, retaining the first failure.
  def cleanup(docker, container, image, level, failure)
    attempt("#{docker} logs #{container}", level:).tap do
      attempt("#{docker} rm --force #{container}")
      attempt("#{docker} rmi #{image}", limit: @timeout.zero? ? 10 : [@timeout, 10].min) if image
      raise(@error) if @error && !failure
    end
  end

  private

  def attempt(cmd, **)
    call(cmd, **)
  rescue StandardError => e
    @error ||= e
  end

  def collect(cmd, wait, out, err, buf, level, limit)
    status = nil
    begin
      emit(@stderr, level, "+ #{cmd} /##{wait.pid}")
      reader = Thread.new { drain(err, @stderr, level, wait.pid) }
      status =
        Timeout.timeout(limit) do
          drain(out, @stdout, level, wait.pid, buf)
          reader.value
          wait.value
        end
    ensure
      unless status
        stop(wait)
        reader&.kill
      end
    end
  end

  def reason(status)
    status.signaled? ? "killed by signal #{status.termsig}" : "exit code ##{status.exitstatus}"
  end

  def stop(wait)
    Process.kill('TERM', -wait.pid)
    wait.join(0.1)
    Process.kill('KILL', -wait.pid)
  rescue Errno::ESRCH
    false
  end

  def drain(stream, target, level, pid, buf = nil)
    stream.each_line do |line|
      buf << line if buf
      emit(target, level, "##{pid}: #{line}")
    end
  end

  def emit(target, level, msg)
    text = msg.encode('UTF-8', invalid: :replace, undef: :replace, replace: '?').delete_suffix("\n")
    if target.respond_to?(level)
      target.public_send(level, text)
    else
      target.print("#{text}\n")
    end
  end
end
