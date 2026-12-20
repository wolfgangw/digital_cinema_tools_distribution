# frozen_string_literal: true
require_relative 'timing'

module DcpInspect
  module Inspection
    # A review aid for MainSubtitle. Ordinary dialogue can use these delimiters too.
    module OpenCaptions
      MINIMUM = 3
      MINIMUM_SHARE = Rational(4, 100)
      SAMPLES = { '25%' => Rational(1, 4), '50%' => Rational(1, 2), '75%' => Rational(3, 4) }.freeze
      EXCERPT = 60
      PAIRS = { '[' => ']', '(' => ')', '/' => '/' }.freeze

      # One instance per CPL reference, even if several reels reuse an asset.
      # Keep candidates out of the exported timed-text summaries.
      class Track
        attr_reader :texts, :matches, :untimed

        def initialize(reel:, origin:, edit_rate:, entry_point:, duration:)
          @reel, @origin = reel, origin
          @first = entry_point / edit_rate.to_r
          @limit = (entry_point + duration) / edit_rate.to_r
          @texts, @matches, @untimed = 0, [], 0
        end

        def inspected!
          @inspected = true
        end

        def inspected?
          @inspected
        end

        def record(text, time_in, time_out, start)
          unless start && time_in && time_out && time_in >= start && time_out > time_in
            @untimed += 1
            return
          end
          # Half-open intervals. A cue crossing EntryPoint is visible at reel start.
          first = time_in - start
          return if first >= @limit || time_out - start <= @first

          @texts += 1
          text = text.gsub(/[[:space:]]+/, ' ').strip
          return unless text.size > 2 && PAIRS[text[0]] == text[-1] && !text[1...-1].strip.empty?

          position = [first - @first, 0.to_r].max
          text = "#{text[0, EXCERPT - 16]}…#{text[-15, 15]}" if text.size > EXCERPT
          @matches << { reel: @reel, text: text, reel_seconds: position, seconds: @origin && @origin + position }
        end
      end

      module_function

      def finding(tracks, edit_rate)
        inspected = tracks.compact.select(&:inspected?)
        texts = inspected.sum(&:texts)
        bracketed = inspected.flat_map(&:matches)
        return nil if bracketed.size < MINIMUM || bracketed.size <= texts * MINIMUM_SHARE

        ordered = bracketed.each_with_index.sort_by { |entry, index| [entry[:reel], entry[:reel_seconds], index] }
        samples = SAMPLES.map do |label, quantile|
          sample = ordered[(ordered.size * quantile).floor].first
          sample.merge(position: label, reel_seconds: sample[:reel_seconds].to_s, seconds: sample[:seconds]&.to_s)
        end
        percent = format('%.1f', 100.0 * bracketed.size / texts)
        untimed = inspected.sum(&:untimed)
        coverage = +''
        coverage << "Inspected #{inspected.size} of #{tracks.size} MainSubtitle references. " if inspected.size < tracks.size
        coverage << "Excluded #{untimed} Text elements with invalid timing. " if untimed.positive?
        { message: "#{coverage}MainSubtitle contains #{bracketed.size} of #{texts} Text elements (#{percent}%) " \
          'enclosed in matching brackets, parentheses or slashes. This may indicate open captions. Review samples: ' +
            samples.map { |sample| describe(sample, edit_rate) }.join('; '),
          bracketed: bracketed.size, texts: texts, samples: samples,
          references: tracks.size, inspected_references: inspected.size, untimed: untimed }
      end

      def describe(sample, edit_rate)
        where = sample[:seconds] ? "composition position #{timecode(sample[:seconds], edit_rate)}" : 'composition timeline unavailable'
        "#{sample[:position]}: reel #{sample[:reel]} at #{timecode(sample[:reel_seconds], edit_rate)}, #{where}: #{sample[:text].inspect}"
      end

      # Interop ticks seldom land on a frame boundary. Name the containing frame.
      def timecode(seconds, edit_rate)
        seconds = Rational(seconds)
        if edit_rate && edit_rate.positive? && edit_rate.denominator == 1
          seconds = Rational((seconds * edit_rate).floor, edit_rate)
        end
        Timing.format_position(seconds, edit_rate)
      end
    end
  end
end
