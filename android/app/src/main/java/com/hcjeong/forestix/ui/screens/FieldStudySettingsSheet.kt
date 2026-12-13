package com.hcjeong.forestix.ui.screens

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.Remove
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.ui.platform.LocalContext
import com.hcjeong.forestix.LocalAppEnvironment
import com.hcjeong.forestix.data.fieldstudy.*
import com.hcjeong.forestix.ui.PreparedZip
import com.hcjeong.forestix.ui.rememberZipDocumentSave
import com.hcjeong.forestix.ui.screens.project.FormSection
import com.hcjeong.forestix.ui.screens.project.MenuPickerRow
import kotlinx.coroutines.launch
import java.util.Locale
import com.hcjeong.forestix.common.UnitSystem
import com.hcjeong.forestix.common.Units
import com.hcjeong.forestix.ui.theme.Forestix
import com.hcjeong.forestix.ui.theme.ForestixBorderedButton
import com.hcjeong.forestix.ui.theme.ForestixProminentButton
import com.hcjeong.forestix.ui.theme.ForestixRadius
import com.hcjeong.forestix.ui.theme.ForestixSpace

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun FieldStudySettingsSheet(onDismiss:()->Unit) {
    val env=LocalAppEnvironment.current
    val state by env.fieldStudy.state.collectAsStateWithLifecycle()
    val settings by env.settings.state.collectAsStateWithLifecycle()
    var draft by remember{mutableStateOf(state.configuration)}
    var saving by remember{mutableStateOf(false)}
    var message by remember{mutableStateOf<String?>(null)}
    var targetsOpen by remember{mutableStateOf(false)}
    val zipSave=rememberZipDocumentSave()
    val exporting=zipSave.busy
    val context=LocalContext.current
    val scope=rememberCoroutineScope()
    LaunchedEffect(state.loaded,state.configuration){if(state.loaded)draft=state.configuration}
    val enabled=state.loaded&&!saving&&!exporting&&state.error==null
    val colors=Forestix.colors
    val type=Forestix.type
    fun distanceLabel(meters:Double)=if(settings.unitSystem==UnitSystem.IMPERIAL)
        String.format(Locale.US,"%.1f ft",Units.metersToFeet(meters)) else String.format(Locale.US,"%.1f m",meters)
    fun updateMethod(method:FieldReferenceMethod){if(enabled)draft=draft.copy(referenceMethods=draft.referenceMethods.map{if(it.id==method.id)method else it})}
    ModalBottomSheet(onDismissRequest={if(!saving&&!exporting)onDismiss()},containerColor=colors.canvas,modifier=Modifier.fillMaxHeight(.96f)){
        CompositionLocalProvider(LocalTextStyle provides type.body,LocalContentColor provides colors.textPrimary){
        Row(Modifier.fillMaxWidth().padding(horizontal=ForestixSpace.md),verticalAlignment=Alignment.CenterVertically){
            Text("Field study",style=type.title,modifier=Modifier.weight(1f).semantics{heading()})
            TextButton(onClick=onDismiss,enabled=!saving&&!exporting){Text("Close")}
        }
        LazyColumn(
            Modifier.fillMaxWidth().weight(1f),
            contentPadding=PaddingValues(start=ForestixSpace.md,end=ForestixSpace.md,top=ForestixSpace.xs,bottom=ForestixSpace.lg),
            verticalArrangement=Arrangement.spacedBy(ForestixSpace.sm),
        ){
            item{FormSection(header="Study protocol",
                footer="Once recording starts, update the protocol version before changing measurement settings."){
                FieldStudyToggle("Record field-study measurements",draft.enabled,enabled){draft=draft.copy(enabled=it)}
                OutlinedTextField(draft.studyId,{draft=draft.copy(studyId=it)},label={Text("Study ID")},singleLine=true,enabled=enabled,modifier=Modifier.fillMaxWidth())
                OutlinedTextField(draft.operatorId,{draft=draft.copy(operatorId=it)},label={Text("Operator ID")},singleLine=true,enabled=enabled,modifier=Modifier.fillMaxWidth())
                OutlinedTextField(draft.protocolVersion,{draft=draft.copy(protocolVersion=it)},label={Text("Protocol version")},singleLine=true,enabled=enabled,modifier=Modifier.fillMaxWidth())
                FieldStudyToggle("Lock protocol",draft.protocolLocked,enabled){draft=draft.copy(protocolLocked=it)}
                FieldStudyNumber("Planned repetitions",draft.plannedRepetitions.toDouble(),1.0..999.0,1.0,enabled){
                    draft=draft.copy(plannedRepetitions=it.toInt(),plannedRepeat=minOf(draft.plannedRepeat,it.toInt()))}
                FieldStudyNumber("Current repetition",draft.plannedRepeat.toDouble(),1.0..draft.plannedRepetitions.toDouble(),1.0,enabled){draft=draft.copy(plannedRepeat=it.toInt())}
            }}
            item{FormSection(header="Recording"){
                FieldStudyToggle("Record elapsed time",draft.recordTiming,enabled){draft=draft.copy(recordTiming=it)}
                FieldStudyToggle("Record failed attempts",draft.recordFailedAttempts,enabled){draft=draft.copy(recordFailedAttempts=it)}
                FieldStudyToggle("Keep AI input and mask",draft.preserveAiInputs,enabled){draft=draft.copy(preserveAiInputs=it)}
            }}
            item{FormSection(header="Target map layer"){
                ForestixBorderedButton("Target catalog / Reference observations",modifier=Modifier.fillMaxWidth(),
                    enabled=enabled&&state.configuration.studyId.isNotBlank()){targetsOpen=true}
                FieldStudyToggle("Show target layer",draft.mapOverlayEnabled,enabled){draft=draft.copy(mapOverlayEnabled=it)}
                FieldStudyToggle("Hide completed targets",draft.hideCompletedTargets,enabled){draft=draft.copy(hideCompletedTargets=it)}
            }}
            item{FormSection(header="AR target overlay",
                footer="Target positions are approximate. Poor GPS hides markers, not measurement."){
                FieldStudyToggle("Show nearby targets in AR",draft.ar.enabled,enabled){draft=draft.copy(ar=draft.ar.copy(enabled=it))}
                FieldStudyNumber("Maximum distance",draft.ar.maximumDistanceM,1.0..100.0,1.0,enabled,displayValue=distanceLabel(draft.ar.maximumDistanceM)){draft=draft.copy(ar=draft.ar.copy(maximumDistanceM=it))}
                FieldStudyNumber("Maximum targets",draft.ar.maximumPoints.toDouble(),1.0..20.0,1.0,enabled){draft=draft.copy(ar=draft.ar.copy(maximumPoints=it.toInt()))}
                FieldStudyNumber("Maximum horizontal uncertainty",draft.ar.maximumHorizontalAccuracyM,0.1..100.0,0.5,enabled,displayValue=distanceLabel(draft.ar.maximumHorizontalAccuracyM)){draft=draft.copy(ar=draft.ar.copy(maximumHorizontalAccuracyM=it))}
                FieldStudyNumber("Maximum position age",draft.ar.maximumFixAgeSeconds,0.1..10.0,0.5,enabled,
                    displayValue=String.format(Locale.US,"%.1f s",draft.ar.maximumFixAgeSeconds)){draft=draft.copy(ar=draft.ar.copy(maximumFixAgeSeconds=it))}
                FieldStudyNumber("Maximum heading age",draft.ar.maximumHeadingAgeSeconds,0.1..10.0,0.5,enabled,
                    displayValue=String.format(Locale.US,"%.1f s",draft.ar.maximumHeadingAgeSeconds)){draft=draft.copy(ar=draft.ar.copy(maximumHeadingAgeSeconds=it))}
                FieldStudyNumber("Maximum heading uncertainty",draft.ar.maximumHeadingErrorDegrees,0.1..45.0,1.0,enabled,
                    displayValue=String.format(Locale.US,"%.1f°",draft.ar.maximumHeadingErrorDegrees)){draft=draft.copy(ar=draft.ar.copy(maximumHeadingErrorDegrees=it))}
                FieldStudyNumber("Range buffer",draft.ar.distanceHysteresisM,0.0..10.0,0.5,enabled,displayValue=distanceLabel(draft.ar.distanceHysteresisM)){draft=draft.copy(ar=draft.ar.copy(distanceHysteresisM=it))}
                FieldStudyToggle("Show target distances",draft.ar.showDistances,enabled){draft=draft.copy(ar=draft.ar.copy(showDistances=it))}
            }}
            if(settings.developerMode){
                for(kind in FieldStudyKind.entries){
                    item{Text(if(kind==FieldStudyKind.DBH)"DBH reference methods" else "Height reference methods",
                        style=type.sectionHead,color=colors.textSecondary,
                        modifier=Modifier.padding(horizontal=ForestixSpace.xs).semantics{heading()})}
                    items(draft.referenceMethods.filter{it.kind==kind},key={it.id}){method->
                        FormSection{
                            OutlinedTextField(method.name,{updateMethod(method.copy(name=it))},label={Text("Method name")},singleLine=true,enabled=enabled,modifier=Modifier.fillMaxWidth())
                            FieldStudyToggle("Enabled",method.enabled,enabled){updateMethod(method.copy(enabled=it))}
                            val units=FieldReferenceUnit.entries.filter{it.supports(kind)}
                            MenuPickerRow("Unit",method.unit.raw,units.map{it.raw}){if(enabled)updateMethod(method.copy(unit=units[it]))}
                            MenuPickerRow("Role",if(method.role==FieldReferenceRole.GROUND_TRUTH)"Ground truth" else "Comparison",listOf("Ground truth","Comparison")){
                                if(enabled)updateMethod(method.copy(role=if(it==0)FieldReferenceRole.GROUND_TRUTH else FieldReferenceRole.COMPARISON))}
                        }
                    }
                    item{ForestixBorderedButton("Add reference method",
                        modifier=Modifier.fillMaxWidth().semantics{contentDescription="Add ${if(kind==FieldStudyKind.DBH)"DBH"else"height"} reference method"},
                        enabled=enabled&&draft.referenceMethods.size<50,icon=Icons.Filled.Add){
                        draft=draft.copy(referenceMethods=draft.referenceMethods+FieldReferenceMethod(
                            name="Comparison ${draft.referenceMethods.count{it.kind==kind}+1}",kind=kind,
                            unit=if(kind==FieldStudyKind.DBH)FieldReferenceUnit.CM else FieldReferenceUnit.M))
                    }}
                }
                item{FormSection(header="Reference visibility"){
                    FieldStudyToggle("Show references during measurement",draft.showReferencesDuringMeasurement,enabled){draft=draft.copy(showReferencesDuringMeasurement=it)}
                }}
            }
            if(state.error!=null||state.issues.isNotEmpty())item{FormSection(header="Archive status"){
                state.error?.let{Text(it,color=colors.confidenceBad)}
                if(state.issues.isNotEmpty())Text("Archive issues: ${state.issues.size}. Original files are retained.",color=colors.confidenceWarn)
            }}
            item{FormSection(header="Archive export",footer="Includes records and raw files. Missing files are listed in audit.json."){
                ForestixBorderedButton("Save complete field-study ZIP",
                    modifier=Modifier.fillMaxWidth(),enabled=state.loaded&&!saving&&!exporting,icon=Icons.Filled.Download){zipSave.prepare {
                    val artifact=FieldStudyExportApplication.build(context,env)
                    val details=artifact.report.distanceWarning ?: "${artifact.report.measurementCount} attempts, ${artifact.report.referenceCount} reference observations and ${artifact.report.rawBundleCount} raw bundles. Integrity issues: ${artifact.report.issues.size}. See audit.json."
                    PreparedZip(artifact.file,"forestix-field-study.zip",details)
                }}
                if(zipSave.hasLastZip)TextButton(onClick=zipSave::saveLastZip,enabled=!saving&&!exporting){Text("Save last ZIP")}
                zipSave.activityLabel?.let{Text(it,style=type.caption,color=colors.textSecondary)}
                zipSave.notice?.let{Text(it,style=type.caption,color=colors.textSecondary)}
                zipSave.details?.let{Text(it,style=type.caption,color=colors.textSecondary)}
                zipSave.error?.let{Text(it,style=type.caption,color=colors.confidenceBad)}
            }}
            item{Column(verticalArrangement=Arrangement.spacedBy(ForestixSpace.xs)){
                ForestixProminentButton(if(saving)"Saving…" else "Save configuration",
                    enabled=enabled,modifier=Modifier.fillMaxWidth()){
                    saving=true;message=null;val next=FieldProtocolBinding.preparing(draft,state.configuration);val developer=settings.developerMode
                    scope.launch{try{env.fieldStudy.saveConfiguration(next,developer);message="Configuration saved."}
                        catch(e:Exception){message=e.message?:"Configuration could not be saved."}finally{saving=false}}
                }
                message?.let{text->Text(text,style=type.caption,color=colors.textSecondary,
                    modifier=Modifier.padding(horizontal=ForestixSpace.xs).semantics{contentDescription="Field study settings: $text"})}
            }}
        }
        }
    }
    if(targetsOpen)FieldStudyTargetsSheet{targetsOpen=false}
}

@Composable private fun FieldStudyToggle(label:String,value:Boolean,enabled:Boolean,onChange:(Boolean)->Unit){
    Row(Modifier.fillMaxWidth(),verticalAlignment=Alignment.CenterVertically,
        horizontalArrangement=Arrangement.spacedBy(ForestixSpace.xs)){
        Text(label,modifier=Modifier.weight(1f));Switch(checked=value,onCheckedChange=onChange,enabled=enabled)}
}
@Composable private fun FieldStudyNumber(label:String,value:Double,range:ClosedFloatingPointRange<Double>,step:Double,enabled:Boolean,displayValue:String?=null,onChange:(Double)->Unit){
    val type=Forestix.type
    val colors=Forestix.colors
    Row(Modifier.fillMaxWidth(),verticalAlignment=Alignment.CenterVertically,
        horizontalArrangement=Arrangement.spacedBy(ForestixSpace.xxs)){
        Column(Modifier.weight(1f),verticalArrangement=Arrangement.spacedBy(2.dp)){
            Text(label,style=type.body,color=colors.textPrimary)
            Text(displayValue?:String.format(Locale.US,if(value%1.0==0.0)"%.0f" else "%.1f",value),
                style=type.caption,color=colors.textSecondary)
        }
        OutlinedIconButton(onClick={onChange((value-step).coerceIn(range))},enabled=enabled&&value>range.start,
            shape=ForestixRadius.control){
            Icon(Icons.Filled.Remove,contentDescription="Decrease $label",modifier=Modifier.size(18.dp))
        }
        OutlinedIconButton(onClick={onChange((value+step).coerceIn(range))},enabled=enabled&&value<range.endInclusive,
            shape=ForestixRadius.control){
            Icon(Icons.Filled.Add,contentDescription="Increase $label",modifier=Modifier.size(18.dp))
        }
    }
}
