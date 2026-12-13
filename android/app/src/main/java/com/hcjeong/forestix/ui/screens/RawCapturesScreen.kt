// Raw captures — developer-only replay console. Lists every stored bundle
// (filesDir/raw-captures), re-runs the CURRENT estimators over them
// (RawCaptureReplay — the SAME production entry points the scan screens
// call), and lets the owner enter field ground truth, inspect the
// original-vs-rerun-vs-truth deltas per capture, export the whole set as a
// ZIP, or clear it. This is the offline algorithm-iteration surface: change
// the estimator, come back here, hit "Re-run all", read the error summary.

package com.hcjeong.forestix.ui.screens

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Error
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.Replay
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.navigation.NavController
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.hcjeong.forestix.LocalAppEnvironment
import com.hcjeong.forestix.common.TruthInput
import com.hcjeong.forestix.data.cruise.DBHEpochRecompute
import com.hcjeong.forestix.sensors.DBHEstimator
import com.hcjeong.forestix.sensors.RawCaptureReplay
import com.hcjeong.forestix.sensors.RawCaptureStore
import com.hcjeong.forestix.sensors.RawCapturePresentation
import com.hcjeong.forestix.sensors.RawCaptureExportAvailability
import com.hcjeong.forestix.data.fieldstudy.FieldStudyExportApplication
import com.hcjeong.forestix.ui.PreparedZip
import com.hcjeong.forestix.ui.rememberZipDocumentSave
import com.hcjeong.forestix.ui.screens.project.FormDivider
import com.hcjeong.forestix.ui.screens.project.FormSection
import com.hcjeong.forestix.ui.theme.Forestix
import com.hcjeong.forestix.ui.theme.ForestixFormActionRow
import com.hcjeong.forestix.ui.theme.ForestixSpace
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.IOException
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import kotlin.math.abs
import kotlin.math.sqrt

private const val REL_TOL = 1e-3

/// Both ZIP choices retain the raw corpus even when Field Log has moved on.
private const val CORPUS_COMPLETENESS_NOTICE =
    "The full raw ZIP includes retakes, deleted readings’ sensor files and incomplete bundles. " +
        "Complete field-study ZIP also includes IDs, references, timings, settings, results and an integrity audit."

/// Minimum scored captures before the ranking table dares to crown a winner
/// (shared with the replay engine so both platforms use the same floor).
private val MIN_RANK_N = RawCaptureReplay.MIN_RANKING_N

/// ONE source for the sweep footers, so the DBH and height views can't drift
/// apart from each other or from the iOS sibling. Both platforms sort by RAW
/// RMSE; the corrected column is an in-sample calibration fit and is
/// labelled as such wherever it appears.
private object SweepCopy {

    /// "scored + skipped == total" is stated explicitly, so a capture that
    /// silently disappeared from the corpus is visible as an arithmetic gap.
    /// `unparseableOnDisk` is OUTSIDE that arithmetic on purpose: those
    /// bundles never reach any listing, so a balanced equation alone would
    /// still hide them.
    fun corpusFooter(
        scored: Int,
        noTruth: Int,
        unreadable: Int,
        total: Int,
        truthNoun: String,
        unparseableOnDisk: Int = 0,
    ): String {
        val accounting = "$scored scored + $noTruth no truth + $unreadable unreadable = $total captures."
        val onDisk = if (unparseableOnDisk > 0) {
            " Plus $unparseableOnDisk bundle" + (if (unparseableOnDisk == 1) "" else "s") +
                " on disk whose manifest can't be read: NOT in the totals above, " +
                "of any kind — this corpus is incomplete."
        } else {
            ""
        }
        if (scored == 0) {
            return accounting + " No captures have a truth value yet — enter true " +
                truthNoun + "s on individual captures, then return here." + onDisk
        }
        var out = accounting + " Ranked over the $scored capture" +
            (if (scored == 1) "" else "s") + " with a ground-truth $truthNoun."
        if (unreadable > 0) {
            out += " Unreadable captures have a truth but their stored bytes " +
                "won't reconstruct — inspect them before trusting the corpus."
        }
        if (scored < MIN_RANK_N) {
            out += " Fewer than $MIN_RANK_N scored captures: no winner is called yet."
        }
        return out + onDisk
    }

    fun rankingFooter(unit: String): String =
        "bias = mean(estimate − truth); RMSE / MAE in $unit. " +
            "Sorted by RAW RMSE — the corrected column never reorders the table. " +
            "corr, a, b come from an IN-SAMPLE fit truth ≈ a + b·estimate on these " +
            "same captures (a calibration fit, not held-out), so corr is optimistic; " +
            "a biased algorithm can look best only after correction. " +
            "No winner is highlighted until n ≥ $MIN_RANK_N."
}

@Composable
fun RawCapturesScreen(nav: NavController) {
    val context = LocalContext.current
    val env = LocalAppEnvironment.current
    val scope = rememberCoroutineScope()
    val colors = Forestix.colors
    val type = Forestix.type

    var refresh by remember { mutableIntStateOf(0) }
    val summaries = remember(refresh) { RawCaptureStore.list(context) }
    // Bundle DIRECTORIES on disk vs manifests that actually parse. A bundle
    // whose manifest is missing or truncated is skipped by list(), so it used
    // to be absent from the total, from every skip counter and from the sweep
    // footer — whose arithmetic still balanced. It is now counted.
    val inventory = remember(refresh) { RawCaptureStore.inventory(context) }
    var heightTrackingCount by remember(refresh) { mutableIntStateOf(RawCaptureStore.heightTrackingCount(context)) }
    androidx.compose.runtime.LaunchedEffect(env.fieldStudy) {
        env.fieldStudy.awaitCaptureEvidence()
        heightTrackingCount = RawCaptureStore.heightTrackingCount(context)
    }
    val totalBytes = remember(refresh) { RawCaptureStore.totalSizeBytes(context) }
    // Free space next to the corpus size: the recorder refuses to start a
    // bundle below 2 GB, so the cruiser must be able to see the margin
    // BEFORE walking into the stand.
    val freeBytes = remember(refresh) { RawCaptureStore.freeSpaceBytes(context) }
    val lowSpace = freeBytes < RawCaptureStore.MIN_FREE_BYTES

    var detailId by remember { mutableStateOf<String?>(null) }
    var diagnosticsExpanded by remember { mutableStateOf(false) }
    var maintenanceExpanded by remember { mutableStateOf(false) }
    var rerunSummary by remember { mutableStateOf<RerunSummary?>(null) }
    var rerunning by remember { mutableStateOf(false) }
    var sweepReport by remember { mutableStateOf<SweepReport?>(null) }
    var sweeping by remember { mutableStateOf(false) }
    var sweepReportHeight by remember { mutableStateOf<SweepReport?>(null) }
    var sweepingHeight by remember { mutableStateOf(false) }
    var clearConfirm by remember { mutableStateOf(false) }
    val zipSave=rememberZipDocumentSave()
    val exporting=zipSave.busy
    var choosingCaptures by remember { mutableStateOf(false) }
    fun exportRaw(ids: Set<String>? = null) {
        zipSave.prepare {
            env.fieldStudy.awaitCaptureEvidence()
            val res = RawCaptureStore.exportZip(context, ids)
            val zip = res.file ?: throw IOException(res.error ?: "Raw archive unavailable.")
            PreparedZip(zip, zip.name, ids?.let { "${it.size} selected captures · Sensor files only" })
        }
    }
    if (choosingCaptures) {
        RawSelectionDialog(summaries, onDismiss = { choosingCaptures = false }) {
            choosingCaptures = false
            exportRaw(it)
        }
    }

    // PREVIEW-THEN-COMMIT over the cruise diameters. Nothing here decides
    // anything — the rule, the tolerance and the skip reasons are
    // DBHEpochRecompute, and the arithmetic is the shipped estimator under it.
    var recomputePlan by remember { mutableStateOf<DBHEpochRecompute.Plan?>(null) }
    var recomputePlanning by remember { mutableStateOf(false) }
    var recomputeConfirming by remember { mutableStateOf(false) }
    // What LANDED. Set only after a run, and it replaces the plan on screen so
    // a stale preview can never be confirmed twice.
    var recomputeResult by remember { mutableStateOf<String?>(null) }

    // Detail overrides the list in-place (single scaffold, iOS push feel).
    val openId = detailId
    if (openId != null) {
        RawCaptureDetail(
            nav = nav,
            id = openId,
            onBack = { detailId = null },
            onTruthSaved = { refresh++ },
        )
        return
    }

    ForestixScaffold(nav, title = "Raw captures") { padding ->
        Column(
            Modifier
                .padding(padding)
                .fillMaxSize()
                .verticalScroll(rememberScrollState())
                .padding(ForestixSpace.md),
            verticalArrangement = Arrangement.spacedBy(ForestixSpace.md),
        ) {
            FormSection(header = "Storage", rowSpacing = ForestixSpace.xs) {
                SummaryLine("Readable captures", "${summaries.size}")
                SummaryLine("On-device size", formatBytes(totalBytes))
                if (heightTrackingCount > 0) SummaryLine("Height tracking traces", "$heightTrackingCount")
                // Directories on disk minus manifests that parse. Anything
                // here is a capture that EXISTS but appears in no list, no
                // total and no sweep — the vanishing class.
                if (inventory.unparseable > 0) {
                    SummaryLine("Unreadable captures", "${inventory.unparseable}", warn = true)
                    Text(
                        "Missing or damaged manifests; excluded from reports and counts. Export the raw ZIP before clearing.",
                        style = type.caption, color = colors.confidenceWarn,
                    )
                }
                FormDivider()
                SummaryLine(
                    "Free space",
                    if (lowSpace) "${formatBytes(freeBytes)} · raw recording blocked"
                    else formatBytes(freeBytes),
                    warn = lowSpace,
                )
            }

            RawActionsSection(header = "Export", footer = CORPUS_COMPLETENESS_NOTICE) {
                RawActionRow(title = "Save complete field-study ZIP", icon = Icons.Filled.Download,
                    enabled = !exporting) {
                    zipSave.prepare {
                        check(env.fieldStudy.state.value.loaded){"Field-study archive is still loading. Retry shortly."}
                        val artifact=FieldStudyExportApplication.build(context,env)
                        val details=artifact.report.distanceWarning ?: "${artifact.report.measurementCount} attempts and ${artifact.report.rawBundleCount} raw bundles. Integrity issues: ${artifact.report.issues.size}. See audit.json."
                        PreparedZip(artifact.file,"forestix-field-study.zip",details)
                    }
                }
                FormDivider(startIndent = ForestixSpace.md)
                RawActionRow(
                    title = "Select raw captures…",
                    icon = Icons.Filled.Download,
                    enabled = !exporting && summaries.isNotEmpty(),
                ) { choosingCaptures = true }
                FormDivider(startIndent = ForestixSpace.md)
                RawActionRow(
                    title = "Save all raw captures (ZIP)",
                    icon = Icons.Filled.Download,
                    // Unreadable bundles still count here: this is the only
                    // way to get their bytes off the phone.
                    enabled = RawCaptureExportAvailability.canExportRaw(inventory,exporting,heightTrackingCount),
                ) {
                    exportRaw()
                }
                if (zipSave.hasLastZip) {
                    FormDivider(startIndent = ForestixSpace.md)
                    RawActionRow(title = "Save last ZIP", icon = Icons.Filled.Download,
                        enabled = !exporting, onClick = zipSave::saveLastZip)
                }
                listOfNotNull(zipSave.activityLabel, zipSave.notice, zipSave.details).forEach {
                    Text(it, style = type.caption, color = colors.textSecondary,
                        modifier = Modifier.padding(horizontal = ForestixSpace.md, vertical = ForestixSpace.xxs))
                }
            }

            RawActionsSection {
                RawDisclosureRow("Diagnostics", diagnosticsExpanded) { diagnosticsExpanded = !diagnosticsExpanded }
                if (diagnosticsExpanded) {
                    FormDivider(startIndent = ForestixSpace.md)
                    RawActionRow(
                        title = if (rerunning) "Replaying captures…" else "Replay all captures",
                        icon = Icons.Filled.Replay,
                        enabled = summaries.isNotEmpty() && !rerunning,
                    ) {
                        rerunning = true
                        scope.launch {
                            val s = withContext(Dispatchers.Default) { runReRunAll(context) }
                            rerunSummary = s
                            rerunning = false
                        }
                    }
                    FormDivider(startIndent = ForestixSpace.md)
                    RawActionRow(
                        title = if (sweeping) "Comparing…" else "Compare algorithms (DBH)",
                        icon = Icons.Filled.Replay,
                        enabled = summaries.any { it.kind == "dbh" } && !sweeping,
                    ) {
                        sweeping = true
                        scope.launch {
                            val s = withContext(Dispatchers.Default) { runSweep(context) }
                            sweepReport = s
                            sweeping = false
                        }
                    }
                    FormDivider(startIndent = ForestixSpace.md)
                    RawActionRow(
                        title = if (sweepingHeight) "Comparing…" else "Compare algorithms (height)",
                        icon = Icons.Filled.Replay,
                        enabled = summaries.any { it.kind == "height" } && !sweepingHeight,
                    ) {
                        sweepingHeight = true
                        scope.launch {
                            val s = withContext(Dispatchers.Default) { runSweepHeight(context) }
                            sweepReportHeight = s
                            sweepingHeight = false
                        }
                    }
                }
            }

            // Re-run-all error summary.
            if (diagnosticsExpanded) rerunSummary?.let { s ->
                FormSection(header = "Replay summary") {
                    SummaryLine("Bundles replayed", "${s.replayed}/${s.total}")
                    SummaryLine("Changed vs live", "${s.changedVsLive}")
                    SummaryLine("With ground truth", "${s.withTruth}")
                    if (s.withTruth > 0) {
                        SummaryLine("Mean signed error", fmt(s.meanSignedError))
                        SummaryLine("Median signed error", fmt(s.medianSignedError))
                    }
                }
            }

            if (diagnosticsExpanded) {
                sweepReport?.let { SweepView(it) }
                sweepReportHeight?.let { SweepView(it) }
            }

            // RECOMPUTE DIAMETERS — preview, then commit. It lives in this
            // console because that is where the evidence is: a tree only HAS a
            // bundle when raw capture was on, and this rewrites measured field
            // data from those bundles. The counts, the largest move, the mean
            // move and every per-tree before/after are on screen BEFORE the
            // confirm, because "47 diameters changed" is a thing the cruiser
            // should get to read before it happens rather than after.
            RawActionsSection {
                RawDisclosureRow("Maintenance", maintenanceExpanded) { maintenanceExpanded = !maintenanceExpanded }
                if (maintenanceExpanded) {
                    FormDivider(startIndent = ForestixSpace.md)
                    RawActionRow(
                        title = if (recomputePlanning) "Checking diameters…" else "Check stored diameters",
                        icon = Icons.Filled.Replay,
                        enabled = !recomputePlanning,
                    ) {
                        recomputePlanning = true
                        recomputeResult = null
                        scope.launch {
                            // Read the trees off the store first, then replay the
                            // depth bundles — the second is the slow half and it
                            // touches no repository.
                            val projects = DBHEpochRecompute.loadProjects(
                                env.projectRepository, env.plotRepository, env.treeRepository)
                            val bundles = DBHEpochRecompute.indexBundles(context)
                            var merged = DBHEpochRecompute.Plan()
                            for (p in projects) {
                                merged = merged.merged(DBHEpochRecompute.plan(bundles, p))
                            }
                            recomputePlan = merged
                            recomputePlanning = false
                        }
                    }
                    Text("Estimator epoch ${DBHEstimator.ESTIMATOR_EPOCH} · ${DBHEpochRecompute.EXPLANATION}",
                        style = type.caption, color = colors.textSecondary,
                        modifier = Modifier.padding(horizontal = ForestixSpace.md, vertical = ForestixSpace.xs))
                    recomputeResult?.let {
                        Text(it, style = type.caption, color = colors.textSecondary,
                            modifier = Modifier.padding(horizontal = ForestixSpace.md, vertical = ForestixSpace.xs))
                    }
                    FormDivider(startIndent = ForestixSpace.md)
                    RawActionRow(
                        title = "Clear all raw captures",
                        icon = Icons.Filled.Delete,
                        enabled = RawCaptureExportAvailability.canExportRaw(inventory,exporting,heightTrackingCount),
                        destructive = true,
                    ) { clearConfirm = true }
                }
            }

            if (maintenanceExpanded) recomputePlan?.let { plan ->
                FormSection(
                    header = "What would change",
                    footer = "${plan.treesSeen} trees checked · ${plan.skips.size} left alone.",
                ) {
                    if (plan.isEmpty) {
                        // A button that would do nothing is worse than a
                        // sentence saying so — it invites the tap and then
                        // reports zero.
                        Text(
                            DBHEpochRecompute.NOTHING_TO_DO,
                            style = type.caption, color = colors.textSecondary,
                        )
                    } else {
                        SummaryLine("Trees to rewrite", "${plan.changes.size}")
                        SummaryLine(
                            "Mean change", DBHEpochRecompute.signedCm(plan.meanDeltaCm))
                        plan.largestChange?.let { largest ->
                            SummaryLine(
                                "Largest change",
                                DBHEpochRecompute.signedCm(largest.deltaCm) +
                                    " · " + largest.treeLabel,
                            )
                        }
                        FormDivider()
                        ForestixFormActionRow(
                            title = "Rewrite ${plan.changes.size} diameters",
                            icon = Icons.Filled.Replay,
                            destructive = true,
                        ) { recomputeConfirming = true }
                    }
                }
                if (plan.skips.isNotEmpty()) {
                    FormSection(header = "Left alone", footer = DBHEpochRecompute.SKIP_FOOTER) {
                        plan.skipGroups.forEachIndexed { i, group ->
                            if (i > 0) FormDivider()
                            SummaryLine(group.reason.text, "${group.count}")
                        }
                    }
                }
                if (plan.changes.isNotEmpty()) {
                    FormSection(header = "Every change") {
                        plan.changes.forEachIndexed { i, change ->
                            if (i > 0) FormDivider()
                            Column {
                                Text(
                                    change.treeLabel,
                                    style = type.body, color = colors.textPrimary,
                                )
                                Text(
                                    DBHEpochRecompute.changeLine(change),
                                    style = type.caption, color = colors.textSecondary,
                                    fontFamily = FontFamily.Monospace,
                                )
                            }
                        }
                    }
                }
            }

            // The list.
            RawActionsSection(header = "Captures") {
                if (summaries.isEmpty()) {
                    Text(
                        if (inventory.unparseable > 0) "No readable captures. Export the raw ZIP to keep those files."
                        else "No captures yet. Turn on “Record raw captures” and measure a tree.",
                        style = type.body,
                        color = if (inventory.unparseable > 0) colors.confidenceWarn else colors.textSecondary,
                        modifier = Modifier.padding(ForestixSpace.md),
                    )
                } else {
                    summaries.forEachIndexed { i, s ->
                        if (i > 0) FormDivider(startIndent = ForestixSpace.md)
                        CaptureRow(s) { detailId = s.id }
                    }
                }
            }

            Spacer(Modifier.height(ForestixSpace.lg))
        }
    }

    zipSave.error?.let { msg ->
        AlertDialog(
            onDismissRequest = zipSave::dismissError,
            title = { Text("ZIP not saved") },
            text = { Text(msg) },
            confirmButton = { TextButton(onClick = zipSave::dismissError) { Text("OK") } },
        )
    }

    // THE CONFIRM THE RECOMPUTE MUST PASS BEFORE IT WRITES ANYTHING. The
    // changes are read out of state, never recomputed on the tap, so what the
    // cruiser agreed to is exactly what is written.
    if (recomputeConfirming) {
        val plan = recomputePlan
        AlertDialog(
            onDismissRequest = { recomputeConfirming = false },
            title = { Text("Rewrite ${plan?.changes?.size ?: 0} diameters?") },
            text = { Text(DBHEpochRecompute.CONFIRM_MESSAGE) },
            confirmButton = {
                TextButton(onClick = {
                    recomputeConfirming = false
                    val changes = plan?.changes.orEmpty()
                    if (changes.isNotEmpty()) {
                        scope.launch {
                            val result = DBHEpochRecompute.apply(changes, env.treeRepository)
                            recomputeResult = DBHEpochRecompute.resultText(result)
                            // The preview is spent: every row it described has
                            // either been written or re-read and refused.
                            recomputePlan = null
                        }
                    }
                }) { Text("Rewrite", color = colors.confidenceBad) }
            },
            dismissButton = {
                TextButton(onClick = { recomputeConfirming = false }) { Text("Cancel") }
            },
        )
    }

    if (clearConfirm) {
        AlertDialog(
            onDismissRequest = { clearConfirm = false },
            title = { Text("Clear all raw captures?") },
            text = { Text("Deletes all raw bundles and height tracking traces. This cannot be undone.") },
            confirmButton = {
                TextButton(onClick = {
                    clearConfirm = false
                    scope.launch {
                        env.fieldStudy.awaitCaptureEvidence()
                        RawCaptureStore.clearAll(context)
                        rerunSummary = null
                        sweepReport = null
                        sweepReportHeight = null
                        refresh++
                    }
                }) { Text("Delete all", color = colors.confidenceBad) }
            },
            dismissButton = { TextButton(onClick = { clearConfirm = false }) { Text("Cancel") } },
        )
    }
}

@Composable
private fun RawSelectionDialog(
    summaries: List<RawCaptureStore.Summary>, onDismiss: () -> Unit, onSave: (Set<String>) -> Unit,
) {
    val groups = remember(summaries) { summaries.groupBy { shortDate(it.createdAt).take(10) } }
    var selected by remember { mutableStateOf(emptySet<String>()) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Select raw captures") },
        text = {
            LazyColumn {
                item { Text("Sensor files only. Tap a date to select that day.") }
                groups.forEach { (date, captures) ->
                    item {
                        val ids = captures.map { it.id }
                        val all = selected.containsAll(ids)
                        TextButton(onClick = { selected = if (all) selected - ids.toSet() else selected + ids }) {
                            Text("${date.ifBlank { "Unknown date" }} · ${ids.count { it in selected }}/${ids.size}  ${if (all) "Clear" else "Select day"}")
                        }
                    }
                    items(captures, key = { it.id }) { capture ->
                        val id = capture.id
                        CaptureRow(capture, selected = id in selected) {
                            selected = if (id in selected) selected - id else selected + id
                        }
                    }
                }
            }
        },
        confirmButton = {
            TextButton(enabled = selected.isNotEmpty(), onClick = { onSave(selected) }) {
                Text("Save ZIP (${selected.size})")
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}

@Composable
private fun CaptureRow(s: RawCaptureStore.Summary, selected: Boolean? = null, onClick: () -> Unit) {
    val colors = Forestix.colors
    val type = Forestix.type
    Row(
        Modifier.fillMaxWidth()
            .heightIn(min = 48.dp)
            .clickable(role = Role.Button, onClick = onClick)
            .padding(horizontal = ForestixSpace.md, vertical = ForestixSpace.xs),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(ForestixSpace.xs),
    ) {
        Column(Modifier.weight(1f)) {
            val head = buildString {
                append(if (s.kind == "height") "Height" else s.kind.uppercase(Locale.US))
                s.treeNumber?.let { append(" · Tree ").append(it) }
            }
            val reading = s.liveValue?.let { "${fmt(it)} ${s.unit}" } ?: "No valid measurement"
            Text("$head · $reading", style = type.bodyBold, color = colors.textPrimary)
            val sub = buildString {
                append(shortDate(s.createdAt))
                append(" · ").append(s.mode)
                s.tier?.let { append(" · ").append(it) }
                s.truthValue?.let { append(" · Reference ").append(fmt(it)).append(" ").append(s.unit) }
            }
            Text(sub, style = type.caption, color = colors.textSecondary)
        }
        if (s.selfCheckStatus == "fail") {
            Icon(Icons.Filled.Error, contentDescription = "Replay check failed",
                tint = colors.confidenceBad, modifier = Modifier.size(18.dp))
        }
        if (selected != null) Checkbox(checked = selected, onCheckedChange = null)
        else Icon(
            Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null,
            tint = colors.textTertiary, modifier = Modifier.size(14.dp),
        )
    }
}

@Composable
private fun SummaryLine(label: String, value: String, warn: Boolean = false) {
    val colors = Forestix.colors
    val type = Forestix.type
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(ForestixSpace.xs)) {
        Text(label, style = type.body, color = colors.textPrimary, modifier = Modifier.weight(1f))
        Text(
            value, style = type.body,
            color = if (warn) colors.confidenceWarn else colors.textSecondary,
            textAlign = TextAlign.End,
            modifier = Modifier.weight(1f),
        )
    }
}

@Composable
private fun RawActionsSection(
    header: String? = null,
    footer: String? = null,
    content: @Composable ColumnScope.() -> Unit,
) = FormSection(header = header, footer = footer, contentPadding = PaddingValues(0.dp),
    rowSpacing = 0.dp, content = content)

/** Raw lists use the same action buttons as Settings and Map Settings. */
@Composable
private fun RawActionRow(
    title: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    enabled: Boolean = true,
    destructive: Boolean = false,
    onClick: () -> Unit,
) = ForestixFormActionRow(title, icon, enabled = enabled, destructive = destructive,
    horizontalPadding = ForestixSpace.md, onClick = onClick)

@Composable
private fun RawDisclosureRow(title: String, expanded: Boolean, onClick: () -> Unit) =
    ForestixFormActionRow(
        title, if (expanded) Icons.Filled.ExpandLess else Icons.Filled.ExpandMore,
        modifier = Modifier.semantics { stateDescription = if (expanded) "Expanded" else "Collapsed" },
        horizontalPadding = ForestixSpace.md, onClick = onClick,
    )

// MARK: - Detail

@Composable
private fun RawCaptureDetail(
    nav: NavController,
    id: String,
    onBack: () -> Unit,
    onTruthSaved: () -> Unit,
) {
    val env=LocalAppEnvironment.current
    val settings by env.settings.state.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val colors = Forestix.colors
    val type = Forestix.type

    var reloadKey by remember { mutableIntStateOf(0) }
    val data = remember(id, reloadKey) { loadDetail(context, id) }
    var truthText by remember(id) { mutableStateOf("") }
    // Result of the last Save / Clear — the console never changes a stored
    // truth without saying what it did.
    var truthStatus by remember(id) { mutableStateOf<String?>(null) }
    var clearTruthConfirm by remember(id) { mutableStateOf(false) }
    var informationExpanded by remember(id) { mutableStateOf(false) }

    ForestixScaffold(nav, title = "Capture detail") { padding ->
        Column(
            Modifier
                .padding(padding)
                .fillMaxSize()
                .verticalScroll(rememberScrollState())
                .padding(ForestixSpace.md),
            verticalArrangement = Arrangement.spacedBy(ForestixSpace.md),
        ) {
            if (data == null) {
                FormSection {
                    Text("Capture unavailable.", style = type.body, color = colors.textSecondary)
                }
                RawActionsSection {
                    RawActionRow("Back to captures", Icons.AutoMirrored.Filled.ArrowBack, onClick = onBack)
                }
                return@Column
            }

            FormSection(header = "Results (${data.unit})", rowSpacing = ForestixSpace.xs) {
                val kind = if (data.kind == "height") "Height" else data.kind.uppercase(Locale.US)
                SummaryLine("Measurement", data.treeNumber?.let { "$kind · Tree $it" } ?: kind)
                FormDivider()
                SummaryLine(if(data.usesExactEvidence)"Displayed measurement"else"Legacy recorded result",
                    data.liveValue?.let { "${fmt(it)} ${data.unit}" } ?: "No valid measurement")
                if(data.usesExactEvidence)SummaryLine("Canonical fit (separate)",data.canonicalValue?.let{"${fmt(it)} ${data.unit}"}?:"—")
                SummaryLine("Re-run (current)", data.rerunValue?.let { "${fmt(it)} ${data.unit}" } ?: "—")
                if (data.kind == "height") {
                    SummaryLine("Re-run (reposed d_h)",
                        data.rerunReposed?.let { "${fmt(it)} ${data.unit}" } ?: "—")
                }
                data.truthValue?.let { SummaryLine("Truth", "${fmt(it)} ${data.unit}") }
                FormDivider()
                // Deltas.
                if (data.liveValue != null && data.rerunValue != null) {
                    SummaryLine("Δ re-run − live", fmt(data.rerunValue - data.liveValue))
                }
                if (data.truthValue != null && data.rerunValue != null) {
                    SummaryLine("Δ re-run − truth", fmt(data.rerunValue - data.truthValue))
                }
                if (data.truthValue != null && data.liveValue != null) {
                    SummaryLine("Δ live − truth", fmt(data.liveValue - data.truthValue))
                }
                if (data.perFrame.isNotEmpty()) {
                    FormDivider()
                    SummaryLine("Per-frame", data.perFrame.joinToString(" ") { fmt(it) })
                }
            }

            // Truth entry — persists into the manifest. An empty or
            // unparseable field can NEVER reach the store: Save leaves the
            // stored value (and the typed text) exactly as they were, so a
            // stored truth is only ever removed by the explicit Clear below.
            //
            // This is the DESK console, not a field-entry surface: it types in
            // the bundle's own metric base, stated in the header and in the
            // placeholder. There is no per-entry unit toggle here (that lives
            // on the scan screens, where the cruiser's active system decides),
            // but the unit is still RECORDED with the value, so every truth in
            // the corpus carries a truth_unit and nothing has to be inferred.
            val consoleQuantity =
                if (data.kind == "height") TruthInput.Quantity.HEIGHT
                else TruthInput.Quantity.DIAMETER
            val consoleUnit = TruthInput.defaultUnit(consoleQuantity, imperial = false)
            if(settings.developerMode&&data.allowsTruth)FormSection(
                header = "Ground truth (${data.unit})",
                footer = "Used as the replay reference. Blank or invalid input leaves the saved value unchanged.",
            ) {
                Row(
                    Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(ForestixSpace.xs),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    OutlinedTextField(
                        value = truthText,
                        // ',' is accepted as the decimal separator and normalised.
                        onValueChange = { truthText = TruthInput.sanitize(it) },
                        placeholder = {
                            Text(TruthInput.promptLabel(consoleQuantity, consoleUnit))
                        },
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Decimal),
                        modifier = Modifier.weight(1f),
                    )
                    TextButton(
                        onClick = {
                            // Save guard: an empty or unparseable field NEVER
                            // overwrites a stored truth, and the input is left
                            // alone so nothing typed is lost.
                            //
                            // parsePositiveBASE, not parsePositive: the value
                            // stored is the metric base and `consoleUnit` is
                            // what the field says it is being typed in. They
                            // agree today only because this console is
                            // hardcoded metric — the shared helper exists so
                            // that adding a toggle here cannot leave a number
                            // unconverted under a truth_unit that says it was
                            // converted.
                            val v = TruthInput.parsePositiveBase(truthText, consoleUnit)
                            if (v == null) {
                                truthStatus = if (TruthInput.normalized(truthText).isEmpty()) {
                                    "Nothing entered — stored truth left as it was."
                                } else {
                                    "Not a number — stored truth left as it was."
                                }
                                return@TextButton
                            }
                            scope.launch {
                                // The field is cleared ONLY on SAVED. QUEUED
                                // means the bundle is still being written and
                                // the value is not in any manifest yet — the
                                // console reaches finished bundles, so this is
                                // the belt-and-braces branch.
                                if(!env.settings.state.value.developerMode){truthStatus="Ground-truth editing requires developer mode.";return@launch}
                                when (RawCaptureStore.setTruth(context, id, v, consoleUnit)) {
                                    RawCaptureStore.TruthWrite.SAVED -> {
                                        truthStatus = "Truth saved."
                                        truthText = ""
                                    }
                                    RawCaptureStore.TruthWrite.QUEUED ->
                                        truthStatus = RawCaptureStrings.TRUTH_PENDING
                                    RawCaptureStore.TruthWrite.FAILED ->
                                        truthStatus = RawCaptureStrings.TRUTH_WRITE_FAILED
                                }
                                reloadKey++
                                onTruthSaved()
                            }
                        },
                    ) { Text("Save") }
                }
                TruthInput.fieldWarning(truthText, consoleQuantity, consoleUnit)?.let { w ->
                    TruthFieldWarning(w)
                }
                // Clearing a stored truth is EXPLICIT.
                if (data.truthValue != null) {
                    ForestixFormActionRow(
                        title = "Clear stored truth",
                        icon = Icons.Filled.Delete,
                        destructive = true,
                    ) { clearTruthConfirm = true }
                }
                truthStatus?.let { st ->
                    Text(st, style = type.caption, color = colors.textSecondary)
                }
            }

            RawActionsSection(header = "Replay") {
                RawActionRow("Replay this capture", Icons.Filled.Replay) { reloadKey++ }
            }

            RawActionsSection {
                RawDisclosureRow("Capture information", informationExpanded) { informationExpanded = !informationExpanded }
                if (informationExpanded) {
                    FormDivider(startIndent = ForestixSpace.md)
                    Column(Modifier.padding(ForestixSpace.md), verticalArrangement = Arrangement.spacedBy(ForestixSpace.xs)) {
                        SummaryLine("Recorded", shortDate(data.createdAt))
                        SummaryLine("Device", data.device)
                        SummaryLine("Mode", data.mode)
                        data.frameCount?.let {
                            // Keep visible the thin bursts saved in dusk/canopy or while tracking is lost.
                            if (data.kind == "height") SummaryLine("Aim depth frames", "$it", warn = it < 2)
                            else SummaryLine("Depth frames", "$it", warn = it < 5)
                        }
                        SummaryLine("Self-check", data.selfStatus ?: "—")
                        SummaryLine("Fit tier OK (at capture)", if (data.tierOk) "Yes" else "No")
                        SummaryLine("Operator accepted", if (data.operatorAccepted) "Yes" else "No")
                    }
                }
            }

            RawActionsSection {
                RawActionRow("Back to captures", Icons.AutoMirrored.Filled.ArrowBack, onClick = onBack)
            }

            Spacer(Modifier.height(ForestixSpace.lg))
        }
    }

    if (clearTruthConfirm&&settings.developerMode) {
        AlertDialog(
            onDismissRequest = { clearTruthConfirm = false },
            title = { Text("Remove the stored ground truth?") },
            text = { Text("The hand-measured value for this capture is deleted from the manifest.") },
            confirmButton = {
                TextButton(onClick = {
                    clearTruthConfirm = false
                    scope.launch {
                        // A clear carries no unit — there is no longer a typed
                        // value for one to describe.
                        if(!env.settings.state.value.developerMode){truthStatus="Ground-truth editing requires developer mode.";return@launch}
                        truthStatus = when (RawCaptureStore.setTruth(context, id, null, null)) {
                            RawCaptureStore.TruthWrite.SAVED -> "Truth cleared."
                            RawCaptureStore.TruthWrite.QUEUED ->
                                "Clear pending — applied when the capture is written."
                            RawCaptureStore.TruthWrite.FAILED -> "Couldn't clear the truth."
                        }
                        reloadKey++
                        onTruthSaved()
                    }
                }) { Text("Clear", color = colors.confidenceBad) }
            },
            dismissButton = {
                TextButton(onClick = { clearTruthConfirm = false }) { Text("Cancel") }
            },
        )
    }
}

// MARK: - Data plumbing

private data class DetailData(
    val kind: String,
    val unit: String,
    val createdAt: String,
    val device: String,
    val mode: String,
    val treeNumber: Int?,
    val liveValue: Double?,
    val canonicalValue: Double?,
    val usesExactEvidence: Boolean,
    val allowsTruth: Boolean,
    val selfStatus: String?,
    val truthValue: Double?,
    val rerunValue: Double?,
    val rerunReposed: Double?,
    val perFrame: List<Double>,
    val frameCount: Int?,
    /// Record-time fit verdict (tier not red) — NOT the operator's decision.
    val tierOk: Boolean,
    /// The cruiser actually pressed Accept on this reading.
    val operatorAccepted: Boolean,
)

private fun loadDetail(context: android.content.Context, id: String): DetailData? {
    val m = RawCaptureStore.manifestOf(context, id) ?: return null
    val dir = RawCaptureStore.dirOf(context, id)
    val kind = m.optString("kind")
    val unit = if (kind == "height") "m" else "cm"
    val res = m.optJSONObject("result_live")
    val truth = m.optJSONObject("truth")
    val self = m.optJSONObject("replay_selfcheck")
    val ctx = m.optJSONObject("context")
    val presentation = RawCapturePresentation.from(m.toString())

    var rerun: Double? = null
    var reposed: Double? = null
    val perFrame = ArrayList<Double>()
    try {
        if (kind == "dbh") {
            RawCaptureReplay.rerunDbh(dir, m)?.let {
                rerun = it.value
                perFrame.addAll(it.perFrame)
            }
        } else if (kind == "height") {
            RawCaptureReplay.rerunHeight(m)?.let {
                rerun = it.value
                reposed = it.valueReposed
            }
        }
    } catch (_: Throwable) { /* re-run failed — show as — */ }

    return DetailData(
        kind = kind,
        unit = unit,
        createdAt = m.optString("created_at"),
        device = m.optString("device"),
        mode = ctx?.optString("mode") ?: "quick",
        treeNumber = ctx?.optInt("tree_number", -1)?.takeIf { it >= 0 },
        liveValue = presentation.displayedValue,
        canonicalValue = presentation.canonicalValue,
        usesExactEvidence = presentation.usesExactEvidence,
        allowsTruth = presentation.allowsTruth,
        selfStatus = self?.optString("status")?.takeIf { it.isNotEmpty() },
        truthValue = truth?.optDouble("value")?.takeIf { !it.isNaN() },
        rerunValue = rerun,
        rerunReposed = reposed,
        perFrame = perFrame,
        // `result_live.frame_count` is the cross-platform key; older bundles
        // fall back to the length of the stored frames array.
        frameCount = res?.optInt("frame_count", -1)?.takeIf { it >= 0 }
            ?: m.optJSONObject("dbh")?.optJSONArray("frames")?.length(),
        // Bundles written before the split carry only `accepted` (which meant
        // the operator's decision on Android) — fall back to it so old
        // captures still read sensibly.
        tierOk = res?.optBoolean("tier_ok", res.optString("tier") != "red") ?: false,
        operatorAccepted = res?.optBoolean("operator_accepted", res.optBoolean("accepted")) ?: false,
    )
}

private data class RerunSummary(
    val total: Int,
    val replayed: Int,
    val changedVsLive: Int,
    val withTruth: Int,
    val meanSignedError: Double,
    val medianSignedError: Double,
)

private fun runReRunAll(context: android.content.Context): RerunSummary {
    val summaries = RawCaptureStore.list(context)
    var replayed = 0
    var changed = 0
    val signedErrors = ArrayList<Double>()
    for (s in summaries) {
        val m = RawCaptureStore.manifestOf(context, s.id) ?: continue
        val dir = RawCaptureStore.dirOf(context, s.id)
        val rerun = try { RawCaptureReplay.rerunValue(dir, m) } catch (_: Throwable) { null } ?: continue
        replayed++
        s.liveValue?.let { live ->
            if (abs(rerun - live) > REL_TOL * maxOf(abs(live), 1e-9)) changed++
        }
        s.truthValue?.let { truth -> signedErrors.add(rerun - truth) }
    }
    val mean = if (signedErrors.isEmpty()) 0.0 else signedErrors.average()
    val median = if (signedErrors.isEmpty()) 0.0 else {
        val sorted = signedErrors.sorted()
        sorted[sorted.size / 2]
    }
    return RerunSummary(summaries.size, replayed, changed, signedErrors.size, mean, median)
}

// MARK: - Algorithm sweep (multi-candidate comparison vs truth: DBH + height)

/// Per-algorithm corpus aggregate over the captures that HAVE a truth value.
/// Carries BOTH the raw error stats and a per-algorithm ordinary-least-squares
/// correction fit `truth ≈ a + b·estimate` (in-sample / calibration, NOT
/// held-out) so a systematically-biased algorithm can be judged on how well it
/// ranks AFTER its bias/slope is baked in.
private data class AlgoRank(
    val id: String,
    val label: String,
    val n: Int,               // captures with truth where this algorithm produced a fit
    val bias: Double,         // mean signed error (estimate − truth), in unit
    val rmse: Double,         // RAW RMSE (in unit)
    val mae: Double,          // in unit
    val fitA: Double?,        // OLS intercept a (null = no fit / degenerate)
    val fitB: Double?,        // OLS slope b
    val rmseCorrected: Double, // in-sample RMSE after applying a + b·estimate (= rmse when no fit)
    val fitted: Boolean,      // true when the OLS correction was actually fit
)

/// OLS fit `truth ≈ a + b·estimate` over one candidate's truth-bearing pairs
/// (estimate, truth), plus raw + in-sample corrected error stats. Guards the
/// degenerate cases (n < 2, or zero variance in the estimate) -> no fit,
/// corrected RMSE = raw RMSE, `fitted = false`.
private fun rankOf(id: String, label: String, pairs: List<Pair<Double, Double>>): AlgoRank {
    val n = pairs.size
    if (n == 0) return AlgoRank(id, label, 0, 0.0, 0.0, 0.0, null, null, 0.0, false)
    val errs = pairs.map { (est, truth) -> est - truth }
    val bias = errs.average()
    val mae = errs.sumOf { abs(it) } / n
    val rmse = sqrt(errs.sumOf { it * it } / n)
    val meanX = pairs.sumOf { it.first } / n   // estimate
    val meanY = pairs.sumOf { it.second } / n  // truth
    val varX = pairs.sumOf { (it.first - meanX) * (it.first - meanX) }
    if (n < 2 || varX <= 1e-12) {
        return AlgoRank(id, label, n, bias, rmse, mae, null, null, rmse, false)
    }
    val cov = pairs.sumOf { (it.first - meanX) * (it.second - meanY) }
    val b = cov / varX
    val a = meanY - b * meanX
    val correctedRmse = sqrt(pairs.sumOf { (est, truth) ->
        val r = truth - (a + b * est); r * r
    } / n)
    return AlgoRank(id, label, n, bias, rmse, mae, a, b, correctedRmse, true)
}

/// One capture's row in the per-capture comparison: truth + every candidate's
/// estimate (null = N/A for this capture) + which algorithm won (closest).
private data class SweepCaptureRow(
    val id: String,
    val treeNumber: Int?,
    val truth: Double,
    val values: Map<String, Double?>,
    val winnerId: String?,
)

/// Skip accounting is EXPLICIT: scored + skippedNoTruth + skippedUnreadable
/// == total, always. The old report folded unreadable bundles into "no
/// truth" — a corpus that silently failed to replay looked like a corpus
/// nobody had measured yet.
private data class SweepReport(
    val ranks: List<AlgoRank>,   // best-first (lowest RAW RMSE; N/A-only algorithms last)
    val rows: List<SweepCaptureRow>,
    val total: Int,
    val scored: Int,             // replayed AND carrying a ground truth
    val skippedNoTruth: Int,     // replayed fine, no truth entered yet
    val skippedUnreadable: Int,  // manifest missing / replay threw / no usable inputs
    val unit: String,            // "cm" (DBH) / "m" (height)
    val kindLabel: String,       // "DBH" / "Height"
    /// Bundle directories whose manifest won't parse at all. These have no
    /// kind, so they are OUTSIDE the per-kind arithmetic above — reported
    /// separately rather than silently missing from it.
    val unparseableOnDisk: Int,
)

/// Build the ranked report from per-candidate (estimate, truth) pairs: raw
/// stats + OLS correction fit, ordered best-first by RAW RMSE, N/A-only
/// last. The CORRECTED RMSE is an in-sample calibration fit — using it as
/// the sort key would let an algorithm win on its own fitted residuals, so
/// it is reported but never ranked on (identical rule on iOS).
private fun buildRanks(
    ids: List<Pair<String, String>>,
    pairsById: Map<String, List<Pair<Double, Double>>>,
): List<AlgoRank> = ids.map { (id, label) ->
    rankOf(id, label, pairsById[id] ?: emptyList())
}.sortedWith(compareByDescending<AlgoRank> { it.n > 0 }.thenBy { it.rmse })

/// Run every candidate DBH geometry over the whole corpus and aggregate the
/// error statistics against the hand-measured truth. Pure/off-main (called on
/// Dispatchers.Default, like Re-run all). Skips captures with no truth and
/// reports how many were skipped.
private fun runSweep(context: android.content.Context): SweepReport {
    val summaries = RawCaptureStore.list(context).filter { it.kind == "dbh" }
    val candidates = RawCaptureReplay.DBH_CANDIDATES
    val pairs = LinkedHashMap<String, MutableList<Pair<Double, Double>>>()
    candidates.forEach { pairs[it.id] = ArrayList() }

    val rows = ArrayList<SweepCaptureRow>()
    var scored = 0
    var skippedNoTruth = 0
    var skippedUnreadable = 0
    for (s in summaries) {
        val m = RawCaptureStore.manifestOf(context, s.id)
        if (m == null) { skippedUnreadable++; continue }
        val dir = RawCaptureStore.dirOf(context, s.id)
        val sweep = try { RawCaptureReplay.sweepDbh(dir, m) } catch (_: Throwable) { null }
        if (sweep == null) { skippedUnreadable++; continue }
        val truth = sweep.truth
        if (truth == null) { skippedNoTruth++; continue }
        scored++
        var winnerId: String? = null
        var bestAbs = Double.MAX_VALUE
        for (c in candidates) {
            val est = sweep.estimates[c.id] ?: continue
            pairs[c.id]!!.add(est to truth)
            val ae = abs(est - truth)
            if (ae < bestAbs) { bestAbs = ae; winnerId = c.id }
        }
        rows.add(SweepCaptureRow(s.id, s.treeNumber, truth, sweep.estimates, winnerId))
    }

    val ranks = buildRanks(candidates.map { it.id to it.label }, pairs)
    return SweepReport(
        ranks, rows, summaries.size, scored, skippedNoTruth, skippedUnreadable, "cm", "DBH",
        unparseableOnDisk = RawCaptureStore.inventory(context).unparseable)
}

/// Height mirror of runSweep: every HEIGHT_CANDIDATE over each stored height
/// capture's tangent scalars, same raw + OLS-corrected stats vs the height
/// truth. Works on ALREADY-STORED data — no new geometry, no re-collection.
private fun runSweepHeight(context: android.content.Context): SweepReport {
    val summaries = RawCaptureStore.list(context).filter { it.kind == "height" }
    val candidates = RawCaptureReplay.HEIGHT_CANDIDATES
    val pairs = LinkedHashMap<String, MutableList<Pair<Double, Double>>>()
    candidates.forEach { pairs[it.id] = ArrayList() }

    val rows = ArrayList<SweepCaptureRow>()
    var scored = 0
    var skippedNoTruth = 0
    var skippedUnreadable = 0
    for (s in summaries) {
        val m = RawCaptureStore.manifestOf(context, s.id)
        if (m == null) { skippedUnreadable++; continue }
        val sweep = try { RawCaptureReplay.sweepHeight(m) } catch (_: Throwable) { null }
        if (sweep == null) { skippedUnreadable++; continue }
        val truth = sweep.truth
        if (truth == null) { skippedNoTruth++; continue }
        scored++
        var winnerId: String? = null
        var bestAbs = Double.MAX_VALUE
        for (c in candidates) {
            val est = sweep.estimates[c.id] ?: continue
            pairs[c.id]!!.add(est to truth)
            val ae = abs(est - truth)
            if (ae < bestAbs) { bestAbs = ae; winnerId = c.id }
        }
        rows.add(SweepCaptureRow(s.id, s.treeNumber, truth, sweep.estimates, winnerId))
    }

    val ranks = buildRanks(candidates.map { it.id to it.label }, pairs)
    return SweepReport(
        ranks, rows, summaries.size, scored, skippedNoTruth, skippedUnreadable, "m", "Height",
        unparseableOnDisk = RawCaptureStore.inventory(context).unparseable)
}

@Composable
private fun SweepView(rep: SweepReport) {
    // Best row is crowned only on enough scored captures — below MIN_RANK_N
    // the ordering is noise and a green row would read as a decision.
    val best = rep.ranks.firstOrNull { it.n > 0 }
    val winnerIsCallable = (best?.n ?: 0) >= MIN_RANK_N
    // The lowest CORRECTED RMSE gets its cell tinted (same n floor) so a
    // systematically-biased algorithm that only wins after correction is
    // visible WITHOUT reordering the table.
    val bestCorrectedId =
        if (winnerIsCallable) rep.ranks.filter { it.n > 0 }.minByOrNull { it.rmseCorrected }?.id
        else null
    val truthNoun = if (rep.unit == "m") "height" else "diameter"

    FormSection(
        header = "Corpus",
        footer = SweepCopy.corpusFooter(
            scored = rep.scored,
            noTruth = rep.skippedNoTruth,
            unreadable = rep.skippedUnreadable,
            total = rep.total,
            truthNoun = truthNoun,
            unparseableOnDisk = rep.unparseableOnDisk,
        ),
    ) {
        // scored + skipped == total, always.
        SummaryLine("${rep.kindLabel} captures", "${rep.total}")
        SummaryLine("Scored (with truth)", "${rep.scored}")
        SummaryLine("Skipped (no truth)", "${rep.skippedNoTruth}")
        // Unreadable captures used to be tallied as "no truth" and vanish.
        SummaryLine(
            "Skipped (unreadable)", "${rep.skippedUnreadable}",
            warn = rep.skippedUnreadable > 0,
        )
        // OUTSIDE the arithmetic above: bundles that never reach any listing,
        // so a balanced equation alone would still hide them.
        if (rep.unparseableOnDisk > 0) {
            SummaryLine(
                "Not counted (unreadable on disk)", "${rep.unparseableOnDisk}", warn = true)
        }
        best?.let { b ->
            SummaryLine(
                "Best (lowest raw RMSE)",
                if (winnerIsCallable) b.label else "not called (n < $MIN_RANK_N)",
                warn = !winnerIsCallable,
            )
        }
    }

    FormSection(
        header = "Algorithm ranking (${rep.kindLabel}, vs truth)",
        footer = SweepCopy.rankingFooter(rep.unit),
    ) {
        SweepRankRow("Algorithm", "n", "bias", "RMSE", "corr*", "a", "b",
            header = true, best = false, bestCorrected = false)
        rep.ranks.forEachIndexed { i, r ->
            SweepRankRow(
                r.label,
                if (r.n == 0) "—" else "${r.n}",
                if (r.n == 0) "—" else fmtSigned(r.bias),
                if (r.n == 0) "—" else fmt(r.rmse),
                if (r.n == 0) "—" else fmt(r.rmseCorrected),
                if (r.fitted && r.fitA != null) fmtSigned(r.fitA) else "—",
                if (r.fitted && r.fitB != null) fmt(r.fitB) else "—",
                header = false,
                best = winnerIsCallable && i == 0 && r.n > 0,
                bestCorrected = r.id == bestCorrectedId,
            )
        }
    }

    if (rep.rows.isNotEmpty()) {
        FormSection(header = "Per capture (★ = closest to truth)") {
            rep.rows.forEachIndexed { i, row ->
                if (i > 0) FormDivider()
                SweepCaptureRowView(row, rep.ranks, rep.unit)
            }
        }
    }
}

@Composable
private fun SweepRankRow(
    label: String, n: String, bias: String, rmse: String, corr: String,
    a: String, b: String, header: Boolean, best: Boolean, bestCorrected: Boolean,
) {
    val colors = Forestix.colors
    val type = Forestix.type
    val color = when {
        header -> colors.textSecondary
        best -> colors.confidenceOk
        else -> colors.textPrimary
    }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(label, style = type.caption, color = color, maxLines = 1,
            fontFamily = FontFamily.Monospace, modifier = Modifier.weight(1f))
        Text(n, style = type.caption, color = color, fontFamily = FontFamily.Monospace,
            textAlign = TextAlign.End, modifier = Modifier.width(20.dp))
        Text(bias, style = type.caption, color = color, fontFamily = FontFamily.Monospace,
            textAlign = TextAlign.End, modifier = Modifier.width(44.dp))
        Text(rmse, style = type.caption, color = color, fontFamily = FontFamily.Monospace,
            textAlign = TextAlign.End, modifier = Modifier.width(40.dp))
        Text(corr, style = type.caption,
            color = if (bestCorrected && !header) colors.confidenceOk else color,
            fontFamily = FontFamily.Monospace,
            textAlign = TextAlign.End, modifier = Modifier.width(40.dp))
        Text(a, style = type.caption, color = color, fontFamily = FontFamily.Monospace,
            textAlign = TextAlign.End, modifier = Modifier.width(42.dp))
        Text(b, style = type.caption, color = color, fontFamily = FontFamily.Monospace,
            textAlign = TextAlign.End, modifier = Modifier.width(36.dp))
    }
}

@Composable
private fun SweepCaptureRowView(row: SweepCaptureRow, ranks: List<AlgoRank>, unit: String) {
    val colors = Forestix.colors
    val type = Forestix.type
    Column(Modifier.fillMaxWidth()) {
        val head = buildString {
            row.treeNumber?.let { append("Tree ").append(it).append(" · ") }
            append("truth ").append(fmt(row.truth)).append(" ").append(unit)
        }
        Text(head, style = type.body, color = colors.textPrimary)
        ranks.forEach { r ->
            val v = row.values[r.id]
            val isWinner = r.id == row.winnerId && v != null
            val tint = if (isWinner) colors.confidenceOk else colors.textSecondary
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(
                    (if (isWinner) "★ " else "  ") + r.label,
                    style = type.caption, color = tint,
                    fontFamily = FontFamily.Monospace, modifier = Modifier.weight(1f),
                )
                val cell = if (v == null) "N/A"
                else "${fmt(v)} (${fmtSigned(v - row.truth)})"
                Text(cell, style = type.caption, color = tint, fontFamily = FontFamily.Monospace)
            }
        }
    }
}

private fun fmtSigned(v: Double): String = String.format(Locale.US, "%+.2f", v)

private fun fmt(v: Double): String = String.format(Locale.US, "%.2f", v)

private fun fmt(v: Double?): String = if (v == null) "—" else String.format(Locale.US, "%.2f", v)

private fun formatBytes(bytes: Long): String = when {
    bytes >= 1_048_576 -> String.format(Locale.US, "%.1f MB", bytes / 1_048_576.0)
    bytes >= 1024 -> String.format(Locale.US, "%.0f KB", bytes / 1024.0)
    else -> "$bytes B"
}

private val captureDateFormat = DateTimeFormatter.ofPattern("uuuu-MM-dd HH:mm:ss", Locale.US)
private fun shortDate(iso: String): String = runCatching {
    captureDateFormat.format(Instant.parse(iso).atZone(ZoneId.systemDefault()))
}.getOrElse { iso }
