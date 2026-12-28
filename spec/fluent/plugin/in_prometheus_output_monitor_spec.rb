require 'spec_helper'
require 'fluent/plugin/in_prometheus_output_monitor'
require 'fluent/test/driver/input'
require 'prometheus/client/formats/text'

describe Fluent::Plugin::PrometheusOutputMonitorInput do
  it 'exports the new counter value when an output with the same labels restarts' do
    registry = Prometheus::Client::Registry.new
    allow(Prometheus::Client).to receive(:registry).and_return(registry)
    monitor = Fluent::Plugin::MonitorAgentInput.new
    allow(Fluent::Plugin::MonitorAgentInput).to receive(:new).and_return(monitor)
    info = { 'plugin_category' => 'output', 'plugin_id' => 'delivery', 'type' => 'null' }
    allow(monitor).to receive(:plugins_info_all).and_return([info])

    driver = Fluent::Test::Driver::Input.new(described_class).configure('gauge_all false')
    driver.run do
      labels = { plugin_id: 'delivery', type: 'null' }
      counter = registry.get(:fluentd_output_status_emit_count)
      expect(counter.type).to eq(:counter)
      [8, 2, 5].each do |count|
        info['emit_count'] = count
        driver.instance.update_monitor_info
        expect(counter.get(labels: labels)).to eq(count)
      end
      expect(Prometheus::Client::Formats::Text.marshal(registry)).to include(
        '# TYPE fluentd_output_status_emit_count counter'
      )
    end
  end

  it 'keeps the output metrics as gauges by default' do
    registry = Prometheus::Client::Registry.new
    allow(Prometheus::Client).to receive(:registry).and_return(registry)

    driver = Fluent::Test::Driver::Input.new(described_class).configure('')
    driver.run do
      expect(registry.get(:fluentd_output_status_emit_count).type).to eq(:gauge)
    end
  end

  it 'exports the reset when the monitor restarts with the metric already registered' do
    registry = Prometheus::Client::Registry.new
    allow(Prometheus::Client).to receive(:registry).and_return(registry)
    monitor = Fluent::Plugin::MonitorAgentInput.new
    allow(Fluent::Plugin::MonitorAgentInput).to receive(:new).and_return(monitor)
    info = { 'plugin_category' => 'output', 'plugin_id' => 'delivery', 'type' => 'null' }
    allow(monitor).to receive(:plugins_info_all).and_return([info])
    labels = { plugin_id: 'delivery', type: 'null' }

    counter = nil
    [8, 2].each do |count|
      driver = Fluent::Test::Driver::Input.new(described_class).configure('gauge_all false')
      driver.run do
        info['emit_count'] = count
        driver.instance.update_monitor_info
      end
      metric = registry.get(:fluentd_output_status_emit_count)
      counter ||= metric
      expect(metric).to equal(counter)
      expect(metric.get(labels: labels)).to eq(count)
    end
  end
end
