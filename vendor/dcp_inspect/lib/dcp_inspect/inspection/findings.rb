# frozen_string_literal: true

module DcpInspect
  module Inspection
    class Findings
      attr_reader :errors, :hints, :siginfo, :info

      def initialize
        @errors = []
        @hints = []
        @siginfo = []
        @info = []
        @buckets = { error: @errors, hint: @hints, siginfo: @siginfo, info: @info }.freeze
        @subjects = { error: {}, hint: {}, siginfo: {}, info: {} }.freeze
      end

      def add(level, message, subject: nil)
        bucket = @buckets.fetch(level)
        @subjects[level][bucket.size] = subject if subject
        bucket << message
        message
      end

      def error(message, subject: nil)
        add(:error, message, subject: subject)
      end

      def hint(message, subject: nil)
        add(:hint, message, subject: subject)
      end

      def add_siginfo(message, subject: nil)
        add(:siginfo, message, subject: subject)
      end

      def add_info(message)
        add(:info, message)
      end

      def subject_for(level, index)
        @subjects[level]&.[](index)
      end

      def error_count
        @errors.size
      end

      def errors_since?(mark)
        @errors.size > mark
      end

      def errors_from(mark)
        @errors.drop(mark)
      end
    end
  end
end
