# Fetches the node list of every enabled external reflector so page loads
# never wait on a remote server. Scheduled in config/recurring.yml.
class RefreshExternalReflectorsJob < ApplicationJob
  queue_as :default

  def perform
    ExternalReflector.enabled.find_each(&:refresh_nodes)
  end
end
