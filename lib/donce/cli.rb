# frozen_string_literal: true

# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Yegor Bugayenko
# SPDX-License-Identifier: MIT

require 'open3'
require 'qbash'
require 'timeout'

# qbash's block form stops the command on return and does not drain stderr.
# Avoid the implicit unbounded wait in the block form of popen3.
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
    status = execute(cmd, env, buf, level, limit)
    if check && !status.success?
      raise(StandardError, "The command '#{cmd}' failed (#{reason(status)}) in #{start.ago}\n#{buf}")
    end
    check ? buf : [buf, status.exitstatus || (128 + status.termsig)]
  end

  # Attempt every cleanup command, retaining the first failure.
  def cleanup(docker, container, image, level, failure)
    logs = attempt("#{docker} logs #{container}", level:) if container
    logs.tap do
      attempt("#{docker} rm --force #{container}") if container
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

  def execute(cmd, env, buf, level, limit)
    input, out, err, wait = Open3.popen3(
      env.transform_values(&:to_s), '/bin/bash', '-c', supervised(cmd, limit), pgroup: true
    )
    input.close
    status = collect(cmd, wait, out, err, buf, level, limit)
    status
  ensure
    stop(wait) if wait && !status
    [input, out, err].compact.each { |stream| stream.close unless stream.closed? }
  end

  def supervised(cmd, limit)
    return cmd unless cmd.start_with?('sudo docker ')
    cmd.sub('sudo docker ', "sudo timeout --kill-after=0.1s #{limit.zero? ? limit : limit + 0.1}s docker ")
  end

  def collect(cmd, wait, out, err, buf, level, limit)
    readers = []
    done = Queue.new
    Timeout.timeout(limit) do
      emit(@stderr, level, "+ #{cmd} /##{wait.pid}")
      readers << reading(done, err, @stderr, level, wait.pid)
      readers << reading(done, out, @stdout, level, wait.pid, buf)
      readers.length.times do
        failure = done.pop
        raise(failure) if failure
      end
      wait.value
    end
  ensure
    readers.each(&:kill)
  end

  def reading(done, stream, target, level, pid, buf = nil)
    Thread.new do
      drain(stream, target, level, pid, buf)
      done << nil
    rescue StandardError => e
      done << e
    end
  end

  def reason(status)
    status.signaled? ? "killed by signal #{status.termsig}" : "exit code ##{status.exitstatus}"
  end

  def stop(wait)
    signal?(-wait.pid, 'TERM') || (signal?(wait.pid, 'TERM') if wait.alive?)
    wait.join(0.1)
    signal?(-wait.pid, 'KILL') || (signal?(wait.pid, 'KILL') if wait.alive?)
    wait.join(0.1)
  end

  def signal?(pid, name)
    Process.kill(name, pid).positive?
  rescue Errno::ESRCH, Errno::EPERM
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
