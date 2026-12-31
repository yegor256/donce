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
    end
  end

  def fake(verb)
    path = ENV.fetch('PATH')
    sudo = ENV.delete('DONCE_SUDO')
    Dir.mktmpdir do |dir|
      cli = File.join(dir, 'docker')
      File.write(cli, <<~SH)
        #!/bin/bash
        echo "$1 $$" >> "$0.trace"
        if [[ "$1" == "#{verb}" ]]; then trap '' TERM; exec sleep 3; fi
        if [[ "$1" == run ]]; then
          echo "$MARK"
          echo warning >&2
          if [[ "$MARK" == fail ]]; then exit 124; fi
        fi
      SH
      File.chmod(0o755, cli)
      ENV['PATH'] = "#{dir}:#{path}"
      yield(cli)
    end
  ensure
    ENV['PATH'] = path
    ENV['DONCE_SUDO'] = sudo
  end
end
