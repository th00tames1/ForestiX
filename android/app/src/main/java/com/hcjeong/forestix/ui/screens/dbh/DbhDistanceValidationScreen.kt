package com.hcjeong.forestix.ui.screens.dbh

import android.content.Context
import android.os.SystemClock
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import com.hcjeong.forestix.ui.screens.MeasureShutterBar
import com.hcjeong.forestix.ui.screens.MeasureValuePill
import com.hcjeong.forestix.ui.screens.MeasurePillSize
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import androidx.navigation.NavController
import androidx.navigation.NavBackStackEntry
import com.hcjeong.forestix.LocalAppEnvironment
import com.hcjeong.forestix.ar.ArController
import com.hcjeong.forestix.ar.ArSessionHub
import com.hcjeong.forestix.common.AutoSafetyPolicy
import com.hcjeong.forestix.sensors.*
import com.hcjeong.forestix.ui.Routes
import com.hcjeong.forestix.ui.rememberSafeBack
import kotlinx.coroutines.*
import java.io.File
import java.util.Locale

/** State belongs to the open navigation entry, not to SharedPreferences or
 * saved-state restoration. Configuration changes can keep the current run;
 * popping the entry or killing the process cannot reopen the old run. */
internal class DbhDistanceValidationRun : ViewModel() {
    var series by mutableStateOf<DbhDistanceSeries?>(null)
        private set

    fun begin(value: DbhDistanceSeries) {
        check(series == null)
        series = value
    }
}

internal fun openDbhDistanceValidation(nav: NavController, series: DbhDistanceSeries) {
    nav.navigate(Routes.DBH_DISTANCE_VALIDATION)
    ViewModelProvider(nav.getBackStackEntry(Routes.DBH_DISTANCE_VALIDATION))[DbhDistanceValidationRun::class.java].begin(series)
}

@Composable
fun DbhDistanceValidationScreen(nav:NavController, entry:NavBackStackEntry) {
    val context=LocalContext.current
    val settings by LocalAppEnvironment.current.settings.state.collectAsStateWithLifecycle()
    val back=rememberSafeBack(nav)
    val prefs=remember{context.getSharedPreferences("dbh-distance-validation",Context.MODE_PRIVATE)}
    if(!DbhDistanceSeries.fromMeasure(settings.developerMode,prefs.getBoolean(DbhDistanceSeries.MODE_PREF,false))){TextButton(onClick=back){Text("Back to map")};return}
    val root=remember{File(context.filesDir,DbhDistanceSeries.DIRECTORY)}
    val run=remember(entry){ViewModelProvider(entry)[DbhDistanceValidationRun::class.java]}
    val series=run.series
    var station by remember(series?.id){mutableStateOf<Int?>(null)}
    var checked by remember(series?.id){mutableStateOf(false)}
    var heightDone by remember(series?.id){mutableStateOf(series?.heightSaved(root)==true)}
    val active=series;val target=station
    LaunchedEffect(active?.id){
        station=withContext(Dispatchers.IO){active?.next(root)};checked=true
    }
    if(active!=null && !checked){Text("Preparing validation…",Modifier.systemBarsPadding());return}
    val endTree:()->Unit=back
    if(active==null){TextButton(onClick=back){Text("Back to map")};return}
    if(target==null && (!active.includeHeight || heightDone)){
        Column(Modifier.fillMaxSize().systemBarsPadding().padding(20.dp),verticalArrangement=Arrangement.spacedBy(8.dp)){
            Text("${active.treeID} · 5 of 5 stations saved")
            if(active.includeHeight)Text("Height saved")
            Text("Review or add reference measurements in the Field Log.")
            Text("Export: Raw captures → Complete field-study ZIP.")
            Button(onClick=endTree){Text("Done")}
        }
        return
    }
    val panel:(@Composable ()->Unit)?=target?.let { n -> {
        StationPanel(nav,active,n,root,!active.includeHeight || heightDone,endTree){first->
            station=withContext(Dispatchers.IO){active.next(root,first)}
        }
    } }
    if(active.includeHeight && !heightDone){
        com.hcjeong.forestix.ui.screens.height.HeightScanScreen(nav,distanceSeries=active,stationPanel=panel,
            onValidationHeightSaved={heightDone=true},onEndValidation=endTree)
    }else panel?.invoke()
}

@Composable private fun StationPanel(nav:NavController,active:DbhDistanceSeries,target:Int,root:File,ownsCamera:Boolean,
    endTree:()->Unit,onProgress:suspend (Int)->Unit){
    val controller=ArSessionHub.controller
    val context=LocalContext.current
    var notice by remember{mutableStateOf("")};var busy by remember{mutableStateOf(false)}
    LaunchedEffect(active.id,target){
        if(withContext(Dispatchers.IO){File(root,"${active.id}/${target}m").exists()})
            notice="$target m record incomplete. Retake this station."
    }
    var confirmEnd by remember{mutableStateOf(false)}
    val scope=rememberCoroutineScope()
    BackHandler(busy){}
    if(confirmEnd)AlertDialog(onDismissRequest={confirmEnd=false},title={Text("End this tree early?")},
        text={Text("Saved stations are kept. Uncaptured stations will have no record.")},
        confirmButton={TextButton(onClick={
            confirmEnd=false
            endTree()
        }){Text("End this tree")}},dismissButton={TextButton(onClick={confirmEnd=false}){Text("Continue")}})
    val lifecycle=LocalLifecycleOwner.current.lifecycle
    val history=remember(active.id,target){ArrayDeque<ArDepthFrame>(6)}
    var range by remember(target){mutableStateOf<Double?>(null)}
    DisposableEffect(Unit){val token=ArSessionHub.armRawDepth();onDispose{ArSessionHub.releaseRawDepth(token)}}
    LaunchedEffect(lifecycle,target){
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED){
            try { while(isActive){
                if(!busy){
                    val f=controller.acquireDbhDepthFrame()
                    range=f?.let{DbhDistanceSeries.centreDistance(it,controller.viewWidthPx,controller.viewHeightPx)}
                    if(f!=null && f.rawDepthEvidence!=null && history.lastOrNull()?.rawDepthEvidence?.timestampNanos!=f.rawDepthEvidence.timestampNanos){
                        if(history.size>=6)history.removeFirst();history.addLast(f)
                    }
                }
                delay(180)
            } }finally{history.clear();range=null}
        }
    }
    val capture:()->Unit=capture@{
                if(busy||!lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED))return@capture
                busy=true;notice=""
                scope.launch{
                    try{
                        val deadline=SystemClock.elapsedRealtime()+AutoSafetyPolicy.PAIRED_INPUT_WAIT_MILLIS
                        var input:ArController.DBHShutterInput?=null
                        while(input==null && SystemClock.elapsedRealtime()<=deadline && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)){
                            val p=controller.captureDBHSnapshot()
                            if(p!=null && p.depth.rawDepthEvidence!=null)input=p else{p?.close();delay(AutoSafetyPolicy.PAIRED_INPUT_POLL_MILLIS)}
                        }
                        val shot=input?:error("No paired photo and Raw Depth frame yet. Stay at this mark.")
                        val previous=history.toList()
                        val (photo,prepared)=shot.use{withContext(Dispatchers.Default){
                            val image=requireNotNull(shot.camera.referenceJPEG()){"Photo unavailable."}
                            val tensor=try{shot.camera.convert()}catch(e:CancellationException){throw e}catch(_:Exception){null}
                            image to tensor
                        }}
                        val tracked=try{
                            prepared?.let{(tensor,box)->DBHSnapshotIdentity.processingWorker.run(AutoSafetyPolicy.CAPTURE_PROCESSING_MILLIS){work->
                                work.retryBusy{YoloBoundaryAligner.withShared(context){model->YoloTrackedCapture(model.track(tensor,box,
                                    shot.depth,shot.viewWidth.toFloat(),shot.viewHeight.toFloat(),shot.camera.imageFromViewAffine))}}
                            }}
                        }catch(cancel:CancellationException){throw cancel}catch(_:Exception){null}
                        val cm=withContext(Dispatchers.IO){active.save(root,target,shot.depth,photo,shot.viewWidth,shot.viewHeight,
                            tracked?.observation,tracked!=null,previous)}
                        notice=cm?.let{String.format(Locale.US,"%d m saved · %.1f cm",target,it)}?:"$target m saved · no Auto DBH"
                        onProgress(target+1)
                    }catch(cancel:CancellationException){throw cancel}catch(e:Exception){
                        notice="Not saved. Retry this station. "+e.localizedMessage.orEmpty()
                        onProgress(1)
                    }finally{busy=false}
                }
    }
    Box(Modifier.fillMaxSize()){
        DBHScanScreen(nav,ownsCamera=ownsCamera,stationBusy=busy,stationShutter={ preview ->
            MeasureShutterBar(onCapture=capture,above=preview,valueStrip={
                Column(horizontalAlignment=Alignment.CenterHorizontally,verticalArrangement=Arrangement.spacedBy(4.dp)){
                    MeasureValuePill(active.treeID+" · "+DbhDistanceSeries.mark(target),size=MeasurePillSize.MEDIUM)
                    MeasureValuePill(range?.let{String.format(Locale.US,"Phone: %.2f m",it)}?:"Phone: —",dimmed=true)
                    if(busy || notice.isNotEmpty())MeasureValuePill(if(busy)"Saving…" else notice)
                }
            })
        })
        TextButton(onClick={confirmEnd=true},enabled=!busy,modifier=Modifier.align(Alignment.TopEnd).statusBarsPadding()
            .background(Color.Black.copy(alpha=.65f),androidx.compose.foundation.shape.CircleShape)){Text("End tree",color=Color.White)}
    }
}
