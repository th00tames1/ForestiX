import SwiftUI
import Models
import Sensors

struct DistanceValidationLogSection: View {
    let records:[DistanceValidationLog.Tree]
    let didSave:()->Void
    @State private var selected:DistanceValidationLog.Tree?
    var body:some View {
        Section("1–5 m DBH validation") {
            ForEach(records) { t in
                Button { selected=t } label:{
                    HStack { VStack(alignment:.leading){ Text(t.treeID).font(.headline)
                        Text(String(t.date.prefix(16)).replacingOccurrences(of:"T",with:" ")+" UTC").font(.caption).foregroundStyle(.secondary) }
                        Spacer();Text("\(t.stations.count)/5").monospacedDigit()
                        Image(systemName:"chevron.right").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }.sheet(item:$selected){t in NavigationStack{DistanceValidationDetail(tree:t,didSave:didSave)}}
    }
}

private struct DistanceValidationDetail:View {
    let tree:DistanceValidationLog.Tree
    let didSave:()->Void
    @Environment(\.dismiss) private var dismiss
    @State private var tape:String
    @State private var caliper:String
    @State private var saving=false
    @State private var error:String?
    init(tree:DistanceValidationLog.Tree,didSave:@escaping ()->Void){
        self.tree=tree;self.didSave=didSave
        _tape=State(initialValue:tree.tape.map{String($0)} ?? "")
        _caliper=State(initialValue:tree.caliper.map{String($0)} ?? "")
    }
    var body:some View {
        Form {
            Section("DBH by distance") {
                ForEach(1...5,id:\.self){n in
                    LabeledContent("\(n) m", value:tree.stations[n].map { s in
                        s.auto_dbh_cm.map{String(format:"%.2f cm",$0)} ?? "Saved · no Auto DBH"
                    } ?? (tree.issue == nil ? "Not captured" : "Unavailable"))
                }
                if let h=tree.height {LabeledContent("Height",value:String(format:"%.2f m",h))}
            }
            Section("Reference diameters · optional") {
                referenceField("D-tape (cm)",$tape)
                referenceField("Caliper (cm)",$caliper)
                if let legacy=tree.legacy {LabeledContent("Earlier reference (method unknown)",value:"\(legacy) cm")}
            }
            if let warning=tree.issue ?? error { Text(warning).foregroundStyle(.red) }
            Button(saving ? "Saving…" : "Save references") {
                let a=tape,b=caliper;saving=true;error=nil
                Task {
                    do {
                        try await Task.detached(priority:.utility){try DistanceValidationLog.update(tree,tape:a,caliper:b,root:DBHDistanceSeries.root)}.value
                        didSave();dismiss()
                    } catch {self.error=error.localizedDescription}
                    saving=false
                }
            }.disabled(saving || tree.issue != nil)
        }
        .navigationTitle(tree.treeID)
        .toolbar{ToolbarItem(placement:.cancellationAction){Button("Close"){dismiss()}.disabled(saving)}}
        .interactiveDismissDisabled(saving)
    }
    private func referenceField(_ label:String,_ binding:Binding<String>)->some View {
        HStack { Text(label);Spacer();TextField("Not recorded",text:binding)
            .multilineTextAlignment(.trailing)
            #if os(iOS)
            .keyboardType(.decimalPad)
            #endif
        }.disabled(tree.issue != nil || saving)
    }
}
