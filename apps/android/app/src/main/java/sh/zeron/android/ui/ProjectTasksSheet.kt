package sh.zeron.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp

data class MobileTaskConflictOption(val id: String, val label: String)
data class MobileTaskConflict(
    val id: String,
    val summary: String,
    val isOpen: Boolean,
    val options: List<MobileTaskConflictOption>
)
data class MobileTaskAttempt(
    val id: String,
    val label: String,
    val harness: String,
    val ciPassed: Boolean
)
data class MobileProjectTask(
    val id: String,
    val originProposalId: String,
    val title: String,
    val domain: String,
    val status: String,
    val needsYou: Boolean,
    val attempts: List<MobileTaskAttempt>
)

@Composable
fun ProjectTasksSheet(
    tasks: List<MobileProjectTask>,
    conflicts: List<MobileTaskConflict>,
    onApproveTask: (MobileProjectTask) -> Unit,
    onResolveConflict: (conflictId: String, optionId: String) -> Unit,
    onSelectAttempt: (taskId: String, attemptId: String) -> Unit,
    modifier: Modifier = Modifier
) {
    LazyColumn(
        modifier = modifier.padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        val openConflicts = conflicts.filter { it.isOpen }
        if (openConflicts.isNotEmpty()) {
            item {
                Text(
                    text = "Conflicts Requiring Decision",
                    style = MaterialTheme.typography.titleMedium
                )
            }
            items(openConflicts, key = { it.id }) { conflict ->
                Card(modifier = Modifier.fillMaxWidth()) {
                    Column(
                        modifier = Modifier.padding(12.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Text(text = conflict.summary, style = MaterialTheme.typography.bodyMedium)
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            conflict.options.forEach { opt ->
                                OutlinedButton(onClick = { onResolveConflict(conflict.id, opt.id) }) {
                                    Text(opt.label)
                                }
                            }
                        }
                    }
                }
            }
        }

        item {
            Text(
                text = "Project Tasks",
                style = MaterialTheme.typography.titleMedium
            )
        }
        items(tasks, key = { it.id }) { task ->
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(
                    modifier = Modifier.padding(12.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    Text(text = task.title, style = MaterialTheme.typography.titleSmall)
                    Text(
                        text = "${task.domain} · ${task.status}",
                        style = MaterialTheme.typography.bodySmall
                    )
                    if (task.status == "proposed") {
                        Button(onClick = { onApproveTask(task) }) {
                            Text("Approve and queue")
                        }
                    } else if (task.status == "needsHumanReview" && task.attempts.isNotEmpty()) {
                        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            task.attempts.forEach { att ->
                                OutlinedButton(onClick = { onSelectAttempt(task.id, att.id) }) {
                                    Text("Select & merge: ${att.label} (${att.harness})")
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
