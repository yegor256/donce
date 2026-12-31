# frozen_string_literal: true

# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Yegor Bugayenko
# SPDX-License-Identifier: MIT

require 'minitest/autorun'
require 'stringio'
require_relative '../lib/donce'

class TestTimeout < Minitest::Test
  def test_limits_inline_build
    slow('build', dockerfile: 'FROM scratch')
  end

  def test_limits_home_build
    Dir.mktmpdir { |home| slow('build', home:) }
  end

  def test_limits_run
    slow('run', image: 'local')
  end

  def test_limits_logs_and_still_removes_container
    slow('logs', image: 'local')
  end

  def test_limits_removal
    slow('rm', image: 'local')
  end

  def test_limits_image_removal
    slow('rmi', dockerfile: 'FROM scratch')
  end

  def test_preserves_output_and_environment
    fake('none') do
      out = StringIO.new
      err = StringIO.new
      assert_equal("ok\n", donce(image: 'local', env: { 'MARK' => 'ok' }, stdout: out, stderr: err))
      assert_includes(out.string, ': ok')
      assert_includes(err.string, ': warning')
      refute_includes(out.string, 'warning')
    end
  end

  def test_preserves_run_error_when_logs_time_out
    fake('logs') do
      error =
        assert_raises(ArgumentError) do
          donce(image: 'local', env: { 'MARK' => 'fail' }, timeout: 0.2, stdout: Loog::NULL, stderr: Loog::NULL)
        end
      assert_includes(error.message, 'exit code is #124')
      assert_includes(error.message, 'stdout has 1 lines')
    end
  end

  def test_limits_initial_output
    fake('none') do
      input, output = IO.pipe
      begin
        fill(output)
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        assert_raises(Timeout::Error) do
          Timeout.timeout(2) { donce(image: 'local', timeout: 0.1, stdout: Loog::NULL, stderr: output) }
        end
        assert_operator(Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 1.5)
        assert_operator(Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :>=, 0.09)
      ensure
        input.close
        output.close
      end
    end
  end

  def test_propagates_reader_failure
    fake('stderr') do
      assert_equal(
        'fixture sink unavailable',
        assert_raises(IOError) do
          Timeout.timeout(2) do
            donce(image: 'local', timeout: 0, stdout: Loog::NULL, stderr: RaisingSink.new)
          end
        end.message
      )
    end
  end

  def test_supervises_sudo_command
    fake('run', sudo: true) do |cli|
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_raises(Timeout::Error) { donce(image: 'local', timeout: 0.2, stdout: Loog::NULL, stderr: Loog::NULL) }
      assert_operator(Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 1.5)
      assert_operator(Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :>=, 0.19)
      pid = Integer(File.readlines("#{cli}.trace").to_h(&:split).fetch('run'))
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.8
      sleep(0.02) while alive?(pid) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      refute(alive?(pid), 'the separately grouped Docker fixture must be cancelled by its supervisor')
      assert_includes(File.readlines("#{File.dirname(cli)}/sudo.trace", chomp: true), 'timeout')
    end
  end

  def test_preserves_sudo_exit_status
    fake('none', sudo: true) do
      error =
        assert_raises(ArgumentError) do
          donce(image: 'local', env: { 'MARK' => 'fail' }, timeout: 0, stdout: Loog::NULL, stderr: Loog::NULL)
        end
      assert_includes(error.message, 'exit code is #124')
      assert_includes(error.message, 'stdout has 1 lines')
    end
  end

  def test_returns_when_signals_are_unavailable
    fake('run', sudo: true) do |cli|
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_raises(Timeout::Error) do
        UnsignalableCli.new(0.2, Loog::NULL, Loog::NULL).call('sudo docker run local')
      end
      assert_operator(Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 1.5)
      assert_operator(Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :>=, 0.19)
      pid = Integer(File.readlines("#{cli}.trace").to_h(&:split).fetch('run'))
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.8
      sleep(0.02) while alive?(pid) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      refute(alive?(pid), 'the privileged supervisor must terminate the fixture even when signals fail')
    end
  end

  def test_keeps_timeout_when_tag_is_missing
    fake('build-missing') do |cli|
      assert_raises(Timeout::Error) { donce(dockerfile: 'FROM scratch', timeout: 0.2) }
      assert_includes(File.readlines("#{cli}.trace").to_h(&:split).keys, 'rmi')
    end
  end

  class UnsignalableCli < Kernel.const_get(:DonceCli)
    private

    def signal?(_pid, _name)
      false
    end
  end

  class RaisingSink
    def print(text)
      raise(IOError, 'fixture sink unavailable') if text.start_with?('#')
    end
  end

  private

  def slow(verb, **options)
    fake(verb) do |cli|
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_raises(Timeout::Error) { donce(**options, timeout: 0.2, stdout: Loog::NULL, stderr: Loog::NULL) }
      assert_operator(Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 1.5)
      assert_operator(Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :>=, 0.19)
      calls = File.readlines("#{cli}.trace").to_h(&:split)
      assert_raises(Errno::ESRCH) { Process.kill(0, Integer(calls.fetch(verb))) }
      assert_includes(calls.keys, 'rm') if verb == 'logs'
      if verb == 'build'
        assert_includes(calls.keys, 'rmi')
        assert_empty(Dir.glob("#{cli}.donce-*"))
      end
    end
  end

  def fill(stream)
    loop { stream.write_nonblock('x' * 4096) }
  rescue IO::WaitWritable
    nil
  end

  def alive?(pid)
    Process.kill(0, pid)
    File.read("/proc/#{pid}/stat").split[2] != 'Z'
  rescue Errno::ESRCH, Errno::ENOENT
    false
  end

  def fake(verb, sudo: false)
    path = ENV.fetch('PATH')
    saved = ENV.delete('DONCE_SUDO')
    Dir.mktmpdir do |dir|
      cli = File.join(dir, 'docker')
      File.write(cli, <<~SH)
        #!/bin/bash
        echo "$1 $$" >> "$0.trace"
        if [[ "$1" == build && "#{verb}" != build-missing ]]; then touch "$0.$3"; fi
        if [[ "$1" == "#{verb}" || "$1" == build && "#{verb}" == build-missing ]]; then
          trap '' TERM; exec sleep 3
        fi
        if [[ "$1" == rmi ]]; then
          [[ -f "$0.$2" ]] || exit 1
          rm -f "$0.$2"
        fi
        if [[ "$1" == run && "#{verb}" == stderr ]]; then
          trap '' TERM
          while true; do echo warning >&2; done
        fi
        if [[ "$1" == run ]]; then
          echo "$MARK"
          echo warning >&2
          if [[ "$MARK" == fail ]]; then exit 124; fi
        fi
      SH
      File.chmod(0o755, cli)
      if sudo
        wrapper = File.join(dir, 'sudo')
        File.write(wrapper, <<~SH)
          #!/bin/bash
          echo "$1" >> "$0.trace"
          exec setsid --wait "$@"
        SH
        File.chmod(0o755, wrapper)
        ENV['DONCE_SUDO'] = 'true'
      end
      ENV['PATH'] = "#{dir}:#{path}"
      yield(cli)
    end
  ensure
    ENV['PATH'] = path
    ENV['DONCE_SUDO'] = saved
  end
end
