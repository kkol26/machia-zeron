import UIKit

/// Native `Needs You` sheet for approving proposed subtasks, resolving
/// Project Task Manager conflicts, and picking winning attempts.
final class ProjectTasksViewController: UITableViewController {
    private let client: CoreClient
    private let deviceId: String
    private let projectId: String
    private var pool: ProjectTasksPoolInfo?

    init(client: CoreClient, deviceId: String, projectId: String) {
        self.client = client
        self.deviceId = deviceId
        self.projectId = projectId
        super.init(style: .insetGrouped)
        self.title = "Project Tasks"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .refresh,
            target: self,
            action: #selector(reloadPool)
        )
        reloadPool()
    }

    @objc private func reloadPool() {
        Task { [weak self] in
            guard let self else { return }
            if let loaded = try? await self.client.listProjectTasks(deviceId: self.deviceId, projectId: self.projectId) {
                await MainActor.run {
                    self.pool = loaded
                    self.tableView.reloadData()
                }
            }
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        2
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? "Needs Decision (Conflicts)" : "Project Tasks"
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        guard let pool else { return 0 }
        return section == 0
            ? pool.conflicts.filter { $0.isOpen }.count
            : pool.tasks.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        guard let pool else { return cell }
        if indexPath.section == 0 {
            let open = pool.conflicts.filter { $0.isOpen }
            let conflict = open[indexPath.row]
            cell.textLabel?.text = conflict.summary
            cell.textLabel?.numberOfLines = 0
            cell.detailTextLabel?.text = conflict.options.map { $0.label }.joined(separator: " · ")
        } else {
            let task = pool.tasks[indexPath.row]
            cell.textLabel?.text = task.title
            cell.detailTextLabel?.text = "\(task.domain) · \(task.status)"
            cell.accessoryType = task.needsYou ? .disclosureIndicator : .none
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let pool else { return }
        if indexPath.section == 0 {
            let open = pool.conflicts.filter { $0.isOpen }
            let conflict = open[indexPath.row]
            let alert = UIAlertController(title: "Resolve Conflict", message: conflict.summary, preferredStyle: .actionSheet)
            for opt in conflict.options {
                alert.addAction(UIAlertAction(title: opt.label, style: .default) { [weak self] _ in
                    guard let self else { return }
                    Task {
                        _ = try? await self.client.resolveTaskConflict(
                            deviceId: self.deviceId,
                            projectId: self.projectId,
                            conflictId: conflict.id,
                            chosenOptionId: opt.id,
                            note: nil
                        )
                        self.reloadPool()
                    }
                })
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            present(alert, animated: true)
            return
        }

        let task = pool.tasks[indexPath.row]
        if task.status == "proposed" {
            let alert = UIAlertController(title: task.title, message: task.goal, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Approve and queue", style: .default) { [weak self] _ in
                guard let self else { return }
                Task {
                    _ = try? await self.client.approveSubtaskProposal(
                        deviceId: self.deviceId,
                        projectId: self.projectId,
                        proposalId: task.originProposalId.isEmpty ? nil : task.originProposalId,
                        taskIds: [task.id]
                    )
                    self.reloadPool()
                }
            })
            alert.addAction(UIAlertAction(title: "Close", style: .cancel))
            present(alert, animated: true)
        } else if task.status == "needsHumanReview", !task.attempts.isEmpty {
            let alert = UIAlertController(title: "Select & Merge Attempt", message: task.title, preferredStyle: .actionSheet)
            for att in task.attempts {
                let label = "\(att.label) (\(att.harness)) — \(att.ciPassed ? "CI OK" : "CI Failed")"
                alert.addAction(UIAlertAction(title: label, style: .default) { [weak self] _ in
                    guard let self else { return }
                    Task {
                        _ = try? await self.client.selectTaskAttempt(
                            deviceId: self.deviceId,
                            projectId: self.projectId,
                            taskId: task.id,
                            attemptId: att.id
                        )
                        self.reloadPool()
                    }
                })
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            present(alert, animated: true)
        }
    }
}
