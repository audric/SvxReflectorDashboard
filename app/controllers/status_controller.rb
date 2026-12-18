class StatusController < ApplicationController
  skip_forgery_protection

  def show
    raw = reflector_cached('snapshot', 'trunks', 'satellites', 'cluster_tgs', 'config')
    nodes       = JSON.parse(raw[0] || '{}')
    trunks      = JSON.parse(raw[1] || '{}')
    satellites  = JSON.parse(raw[2] || '{}')
    cluster_tgs = JSON.parse(raw[3] || '[]')
    config      = JSON.parse(raw[4] || '{}')

    status = { 'nodes' => nodes, 'trunks' => trunks, 'satellites' => satellites, 'cluster_tgs' => cluster_tgs }
    status.merge!(config)

    render json: status
  end
end
